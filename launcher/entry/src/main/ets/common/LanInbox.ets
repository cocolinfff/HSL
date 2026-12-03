import { socket } from '@kit.NetworkKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { runtimeDir, installRuntimeZip } from './Runtime';
import { mkdirp, exists, versionDir, versionsDir, activeDir, activePck, sandboxRoot, saveInstance, InstanceMeta, VersionMeta } from './Store';

// Debug-only LAN inbox. The shell listens on TCP 48700 and accepts one
// runtime pack or PCK at a time using a trivial wire format:
//
//     HSL1 <file-name> <byte-size>\n  <raw bytes>
//
// The matching sender is HSL/scripts/push_runtime.py.

const DOMAIN: number = 0x3302;
const TAG: string = 'HSLLanInbox';
const PORT: number = 48700;

class Session {
  conn: socket.TCPSocketConnection | undefined = undefined;
  header: string = '';
  file: fs.File | undefined = undefined;
  name: string = '';
  path: string = '';
  remaining: number = 0;
  total: number = 0;
  got: number = 0;
}

function notifyUi(msg: string): void {
  LanInbox.lastEvent = msg;
  LanInbox.lastReceivedAt = Date.now();
  AppStorage.setOrCreate<number>('hslInboxTick', LanInbox.lastReceivedAt);
}

function writeBytes(s: Session, data: Uint8Array): void {
  if (s.file === undefined || data.length === 0) {
    return;
  }
  const take: number = Math.min(data.length, s.remaining);
  const ab = data.buffer.slice(data.byteOffset, data.byteOffset + take);
  try {
    fs.writeSync(s.file.fd, ab);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'write failed: %{public}s', JSON.stringify(e));
    return;
  }
  s.remaining -= take;
  s.got += take;
  if (s.conn !== undefined) {
    // Backpressure: one ack per write. 71 MB pushed at WiFi speed overflows
    // the socket buffer and NETSTACK resets the connection otherwise.
    s.conn.send({ data: 'K' }).catch(() => { });
  }
  if (s.remaining <= 0) {
    finish(s);
  }
}

function finish(s: Session): void {
  if (s.conn !== undefined) {
    s.conn.send({ data: 'D' }).catch(() => { });
  }
  if (s.file !== undefined) {
    try {
      fs.closeSync(s.file.fd);
    } catch (e) {
    }
    s.file = undefined;
  }
  const path: string = s.path;
  if (s.name.endsWith('.pck')) {
    publishPck(path, s.name);
    return;
  }
  hilog.info(DOMAIN, TAG, 'received %{public}s (%{public}d bytes), installing', s.name, s.got);
  installRuntimeZip(path, 'lan', (msg: string) => {
    hilog.info(DOMAIN, TAG, '%{public}s', msg);
  }).then((r) => {
    hilog.info(DOMAIN, TAG, 'install %{public}s: %{public}s', r.ok ? 'ok' : 'FAILED', r.message);
    notifyUi(r.ok ? ('LAN 已安装运行时 ' + s.name) : ('LAN 安装失败: ' + r.message));
    try {
      fs.unlinkSync(path);
    } catch (e) {
    }
  });
}

function publishPck(path: string, name: string): void {
  const id: string = 'dev';
  const dir: string = versionDir(id);
  mkdirp(dir);
  mkdirp(activeDir());
  try {
    // No symlink: OHOS fs.symlinkSync returns ENOENT in this sandbox. The dev
    // channel publishes the PCK straight to the stable path _cl_ points at.
    try { fs.unlinkSync(activePck()); } catch (e) { }
    fs.renameSync(path, activePck());
    const size: number = fs.statSync(activePck()).size;
    const meta: VersionMeta = {
      id: id,
      name: 'Steam PCK (LAN)',
      importedAt: Date.now(),
      pckBytes: size,
      hasData: false
    };
    const f = fs.openSync(dir + '/meta.json',
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    fs.writeSync(f.fd, JSON.stringify(meta, null, 2));
    fs.closeSync(f.fd);
    const inst: InstanceMeta = {
      id: 'dev',
      name: '原版（LAN 导入）',
      versionId: id,
      mods: [],
      renderScale: 1.0,
      windowMode: 'fullscreen',
      resWidth: 0,
      resHeight: 0,
      keepScreenOn: true,
      mpHost: '',
      consoleUnlocked: false,
      createdAt: Date.now(),
      lastPlayed: Date.now()
    };
    saveInstance(inst);
    hilog.info(DOMAIN, TAG, 'published PCK %{public}s (%{public}d bytes)', name, size);
    notifyUi('LAN 已更新游戏本体 ' + name);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'publish PCK failed: %{public}s', JSON.stringify(e));
    notifyUi('LAN 发布 PCK 失败');
  }
}

function onChunk(s: Session, data: Uint8Array): void {
  if (s.file !== undefined) {
    writeBytes(s, data);
    return;
  }
  for (let i = 0; i < data.length; i++) {
    const c: number = data[i];
    if (c !== 10) {
      if (s.header.length < 512) {
        s.header += String.fromCharCode(c);
      }
      continue;
    }
    const parts: string[] = s.header.trim().split(' ');
    if (parts.length !== 3 || parts[0] !== 'HSL1') {
      hilog.error(DOMAIN, TAG, 'bad header: %{public}s', s.header);
      s.header = '';
      return;
    }
    s.name = parts[1].replace(/[^A-Za-z0-9._-]/g, '_');
    s.total = Number(parts[2]);
    s.remaining = s.total;
    const inbox: string = sandboxRoot() + '/incoming';
    hilog.info(DOMAIN, TAG, 'incomingDir=%{public}s', inbox);
    mkdirp(inbox);
    s.path = inbox + '/' + s.name;
    try {
      s.file = fs.openSync(s.path,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'open %{public}s failed', s.path);
      return;
    }
    hilog.info(DOMAIN, TAG, 'accepting %{public}s (%{public}d bytes)', s.name, s.total);
    const rest = data.slice(i + 1);
    if (rest.length > 0) {
      writeBytes(s, rest);
    }
    return;
  }
}

export class LanInbox {
  private static server: socket.TCPSocketServer | undefined;
  static listening: boolean = false;
  static lastEvent: string = '';
  static lastReceivedAt: number = 0;

  static getPort(): number {
    return PORT;
  }

  static isListening(): boolean {
    return LanInbox.listening;
  }

  // Older shells published versions/<id>/game.pck + a symlink. Symlinks fail in
  // this sandbox, so repair on startup: move the newest PCK to the stable path.
  static repairActive(): void {
    try {
      if (exists(activePck())) {
        return;
      }
      const ids: string[] = fs.listFileSync(versionsDir());
      for (let i = 0; i < ids.length; i++) {
        const pck: string = versionDir(ids[i]) + '/game.pck';
        if (!exists(pck)) {
          continue;
        }
        mkdirp(activeDir());
        try { fs.unlinkSync(activePck()); } catch (e) { }
        fs.renameSync(pck, activePck());
        hilog.info(DOMAIN, TAG, 'repaired active PCK from %{public}s', ids[i]);
        return;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'repairActive failed: %{public}s', JSON.stringify(e));
    }
  }

  static async start(): Promise<void> {
    if (LanInbox.server !== undefined) {
      return;
    }
    LanInbox.repairActive();
    try {
      const server: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
      server.on('connect', (client: socket.TCPSocketConnection) => {
        const session = new Session();
        session.conn = client;
        client.on('message', (info: socket.SocketMessageInfo) => {
          try {
            onChunk(session, new Uint8Array(info.message));
          } catch (e) {
            hilog.error(DOMAIN, TAG, 'chunk failed: %{public}s', JSON.stringify(e));
          }
        });
        client.on('close', () => {
          if (session.file !== undefined && session.remaining > 0) {
            hilog.error(DOMAIN, TAG, 'connection closed with %{public}d bytes missing', session.remaining);
            try {
              fs.closeSync(session.file.fd);
            } catch (e) {
            }
            session.file = undefined;
          }
        });
      });
      await server.listen({ address: '0.0.0.0', port: PORT, family: 1 });
      LanInbox.server = server;
      LanInbox.listening = true;
      AppStorage.setOrCreate<number>('hslInboxTick', Date.now());
      hilog.info(DOMAIN, TAG, 'debug inbox listening on tcp/%{public}d', PORT);
    } catch (e) {
      LanInbox.listening = false;
      hilog.error(DOMAIN, TAG, 'listen failed: %{public}s', JSON.stringify(e));
    }
  }
}
