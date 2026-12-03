import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import plugin from 'libentry.so';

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
