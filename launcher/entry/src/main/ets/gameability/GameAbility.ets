import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import plugin from 'libentry.so';

interface LaunchInfo {
  instanceId: string;
  channel: string;
  pckPath: string;
  modsDir: string;
  saveDir: string;
  logDir: string;
  runtimeDir: string;
  runtimeZipPath: string;
  clArgs: string[];
  extraArgs: string;
  mpHost: string;
  mpPort: string;
  mpClientId: string;
}

const DOMAIN: number = 0x3301;
const TAG: string = 'HSLGame';

export default class GameAbility extends UIAbility {
  private windowMode: string = 'fullscreen';
  private resWidth: number = 0;
  private resHeight: number = 0;
  private keepScreenOn: boolean = true;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const instanceId: string = (want.parameters?.instanceId as string) ?? '';
    const wm: string = (want.parameters?.windowMode as string) ?? 'fullscreen';
    const rw: number = typeof want.parameters?.resWidth === 'number' ? (want.parameters.resWidth as number) : 0;
    const rh: number = typeof want.parameters?.resHeight === 'number' ? (want.parameters.resHeight as number) : 0;
    const keepOn: boolean = typeof want.parameters?.keepScreenOn === 'boolean'
      ? (want.parameters.keepScreenOn as boolean) : true;

    this.windowMode = wm;
    this.resWidth = rw;
    this.resHeight = rh;
    this.keepScreenOn = keepOn;

    hilog.info(DOMAIN, TAG,
      'game start instance=%{public}s mode=%{public}s res=%{public}dx%{public}d uid=%{public}d',
      instanceId, this.windowMode, this.resWidth, this.resHeight, this.context.applicationInfo.uid);
    AppStorage.setOrCreate<string>('gameInstanceId', instanceId);

    const channelRaw: string = (want.parameters?.channel as string) ?? 'coreclr';
    const channel: string = channelRaw.length > 0 ? channelRaw : 'coreclr';
    const pckPath: string = (want.parameters?.pckPath as string) ?? '';
    const modsDir: string = (want.parameters?.modsDir as string) ?? '';
    const saveDir: string = (want.parameters?.saveDir as string) ?? '';
    const logDir: string = (want.parameters?.logDir as string) ?? '';
    const paramRuntimeDir: string = (want.parameters?.runtimeDir as string) ?? '';
    const runtimeDir: string = paramRuntimeDir.length > 0
      ? paramRuntimeDir
      : (this.context.filesDir + '/runtimes/' + channel);
    const runtimeZipPath: string = (want.parameters?.runtimeZipPath as string) ?? '';
    const extraArgsParam: string = (want.parameters?.extraArgs as string) ?? '';
    const clArgsRaw: Object | undefined = want.parameters?.clArgs;
    const clArgs: string[] = [];
    if (Array.isArray(clArgsRaw)) {
      const arr = clArgsRaw as Object[];
      for (let i = 0; i < arr.length; i++) {
        if (typeof arr[i] === 'string' && (arr[i] as string).length > 0) {
          clArgs.push(arr[i] as string);
        }
      }
    } else if (typeof clArgsRaw === 'string' && (clArgsRaw as string).trim().length > 0) {
      const parts: string[] = (clArgsRaw as string).trim().split(/\s+/);
      for (let i = 0; i < parts.length; i++) {
        if (parts[i].length > 0) {
          clArgs.push(parts[i]);
        }
      }
    }

    const mpHost: string = ((want.parameters?.mpHost as string) ?? '').trim();
    let mpPort: string = '';
    const mpPortValue: Object | undefined = want.parameters?.mpPort;
    if (typeof mpPortValue === 'number') {
      const p: number = mpPortValue as number;
      if (Number.isFinite(p) && p > 0) {
        mpPort = Math.floor(p).toString();
      }
    } else if (typeof mpPortValue === 'string') {
      mpPort = (mpPortValue as string).trim();
    }
    let mpClientId: string = '';
    const mpClientIdValue: Object | undefined = want.parameters?.mpClientId;
    if (typeof mpClientIdValue === 'number') {
      const c: number = mpClientIdValue as number;
      if (Number.isFinite(c) && c > 0) {
        mpClientId = Math.floor(c).toString();
      }
    } else if (typeof mpClientIdValue === 'string') {
      mpClientId = (mpClientIdValue as string).trim();
    }

    const launch: LaunchInfo = {
      instanceId: instanceId,
      channel: channel,
      pckPath: pckPath,
      modsDir: modsDir,
      saveDir: saveDir,
      logDir: logDir,
      runtimeDir: runtimeDir,
      runtimeZipPath: runtimeZipPath,
      clArgs: clArgs,
      extraArgs: extraArgsParam,
      mpHost: mpHost,
      mpPort: mpPort,
      mpClientId: mpClientId
    };
    try {
      try {
        fs.mkdirSync(this.context.filesDir, true);
      } catch (me) {
      }
      const path: string = this.context.filesDir + '/launch.json';
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, JSON.stringify(launch, null, 2));
      } finally {
        fs.closeSync(file);
      }
      hilog.info(DOMAIN, TAG, 'launch.json -> %{public}s (runtimeDir=%{public}s)', path, runtimeDir);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'launch.json failed: %{public}s', JSON.stringify(e));
    }
  }

  private applyWindowOptions(win: window.Window): void {
    try {
      win.setWindowKeepScreenOn(this.keepScreenOn).catch(() => { });
    } catch (e) {
    }

    if (this.windowMode === 'fullscreen') {
      try {
        win.setWindowLayoutFullScreen(true).catch(() => { });
        win.maximize(window.MaximizePresentation.ENTER_IMMERSIVE).catch(() => { });
      } catch (e) {
      }
      return;
    }

    // Windowed or borderless windowed mode
    try {
      win.setWindowLayoutFullScreen(false).catch(() => { });
    } catch (e) {
    }
    try {
      win.setWindowDecorVisible(this.windowMode !== 'borderless');
    } catch (e) {
    }
    if (this.resWidth >= 640 && this.resHeight >= 360) {
      try {
        win.resize(this.resWidth, this.resHeight).catch((err: Error) => {
          hilog.warn(DOMAIN, TAG, 'resize failed: %{public}s', JSON.stringify(err));
        });
      } catch (e) {
      }
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.on('windowStageEvent', (data) => {
      plugin.sendWindowEvent(data);
    });
    windowStage.loadContent('pages/Game', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      try {
        const win: window.Window = windowStage.getMainWindowSync();
        this.applyWindowOptions(win);
      } catch (we) {
        hilog.warn(DOMAIN, TAG, 'applyWindowOptions failed: %{public}s', JSON.stringify(we));
      }
    });
  }
}
