import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LanInbox } from '../common/LanInbox';
import {
  storeInit, isDownloadPermissionGranted, ensureDownloadPermission
} from '../common/Store';
import { initStorage, ensureGameCache, isPublic } from '../common/GameStorage';

const DOMAIN: number = 0x3300;
const TAG: string = 'HSLLauncher';

// The launcher process never imports libentry.so / libgodot.so: the shell stays
// a pure ArkUI process and the engine only exists in the :game process.
export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (e) {
    }
    hilog.info(DOMAIN, TAG, 'launcher onCreate');
    // Public Download/HSL is the single data root (AMCL GameStorage pattern).
    // Seed permission state before Launcher renders so it never writes before grant.
    initStorage(this.context);
    storeInit(this.context.filesDir, this.context.resourceManager);
    AppStorage.setOrCreate<boolean>('hslDownloadPermGranted', isDownloadPermissionGranted());
    const initialMode: number = this.context.config.colorMode ?? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
    AppStorage.setOrCreate<number>('hslSystemColorMode', initialMode);
    AppStorage.setOrCreate<number>('hslStorageTick', 0);
    AppStorage.setOrCreate<number>('hslInboxTick', 0);
    AppStorage.setOrCreate<number>('hslThemeTick', 0);
    // Debug-only runtime-pack inbox (TCP 48700).
    LanInbox.start();
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    if (newConfig.colorMode !== undefined &&
      newConfig.colorMode !== ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET) {
      AppStorage.setOrCreate<number>('hslSystemColorMode', newConfig.colorMode);
      AppStorage.setOrCreate<number>('hslThemeTick', Date.now());
      hilog.info(DOMAIN, TAG, 'system colorMode updated=%{public}d', newConfig.colorMode);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Launcher', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      if (isPublic()) {
        // Ask for READ_WRITE_DOWNLOAD_DIRECTORY only after the window is live so
        // the system permission dialog renders cleanly on top.
        ensureDownloadPermission(this.context, false).then((ok: boolean) => {
          hilog.info(DOMAIN, TAG, 'storage public=%{public}s', ok ? 'yes' : 'no');
          if (ok) {
            ensureGameCache().then((cached: boolean) => {
              if (cached) {
                AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
              }
            });
          }
        });
      } else {
        hilog.info(DOMAIN, TAG, 'storage sandbox mode (no download permission required)');
        ensureGameCache().then((cached: boolean) => {
          if (cached) {
            AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
          }
        });
      }
    });
  }
}
