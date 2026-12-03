import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import plugin from 'libentry.so';

interface LaunchInfo {
  instanceId: string;
  pckPath: string;
  modsDir: string;
  saveDir: string;
  logDir: string;
  extraArgs: string;
  channel: string;
  // LAN / HstsRelay multiplayer. Always emitted as strings so the native side's
  // quote-only JSON scanner (napi_init.cpp json_field) reads them reliably.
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

    // Hand the launcher's paths to the native side; it turns them into the
    // engine command line and the HSL_* environment the engine patches read.
    const pckPath: string = (want.parameters?.pckPath as string) ?? '';
    const modsDir: string = (want.parameters?.modsDir as string) ?? '';
    const saveDir: string = (want.parameters?.saveDir as string) ?? '';
    const logDir: string = (want.parameters?.logDir as string) ?? '';
    const extraArgs: string = (want.parameters?.extraArgs as string) ?? '';
    // Which runtime channel this app is: coreclr/beta bring their own .NET
    // payload as rawfile and need the managed directory exported.
    const channel: string = (want.parameters?.channel as string) ?? '';
    // Multiplayer target, optional. Accept either string or number from the
    // Want (ArkTS callers differ) and normalise to strings; empty means "keep
    // the game's default" (127.0.0.1:33771).
    const mpHost: string = ((want.parameters?.mpHost as string) ?? '').trim();
    // Accept number or string (callers differ); empty means "keep default".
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
      pckPath: pckPath,
      modsDir: modsDir,
      saveDir: saveDir,
      logDir: logDir,
      extraArgs: extraArgs,
      channel: channel,
      mpHost: mpHost,
      mpPort: mpPort,
      mpClientId: mpClientId
    };
    try {
      const path: string = this.context.filesDir + '/launch.json';
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, JSON.stringify(launch));
      fs.closeSync(file);
      hilog.info(DOMAIN, TAG, 'launch.json -> %{public}s', path);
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
