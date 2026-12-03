import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LanInbox } from '../common/LanInbox';
import { storeInit, loadLauncherSettings } from '../common/Store';
import { getThemePalette } from '../common/Theme';
import { initStorage, requestDownloadPermission, ensureGameCache } from '../common/GameStorage';

const DOMAIN: number = 0x3300;
const TAG: string = 'HSLLauncher';

// The launcher process never imports libentry.so / libgodot.so: the shell stays
// a pure ArkUI process and the engine only exists in the :game process.
export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    hilog.info(DOMAIN, TAG, 'launcher onCreate');
    // Public Download/HSL is the single data root (AMCL GameStorage pattern).
    // Ask for the directory permission, then (re)initialise and start the inbox.
    initStorage(this.context);
    storeInit(this.context.filesDir, this.context.resourceManager);
    const savedTheme = getThemePalette(loadLauncherSettings().uiTheme);
    this.context.getApplicationContext().setColorMode(
      savedTheme.isDark
        ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
        : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
    );
    AppStorage.setOrCreate<number>('hslStorageTick', 0);
    AppStorage.setOrCreate<number>('hslInboxTick', 0);
    AppStorage.setOrCreate<number>('hslThemeTick', 0);
    requestDownloadPermission(this.context).then((ok: boolean) => {
      initStorage(this.context);
      storeInit(this.context.filesDir, this.context.resourceManager);
      hilog.info(DOMAIN, TAG, 'storage public=%{public}s', ok ? 'yes' : 'no');
      AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
      ensureGameCache().then(() => {
        AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
      });
    });
    // Debug-only runtime-pack inbox (TCP 48700).
    LanInbox.start();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Launcher', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
