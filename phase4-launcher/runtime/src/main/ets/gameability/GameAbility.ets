import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import plugin from 'libentry.so';

const DOMAIN: number = 0x3301;
const TAG: string = 'HSLGame';

export default class GameAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const instanceId: string = (want.parameters?.instanceId as string) ?? '';
    hilog.info(DOMAIN, TAG, 'game process start, instance=%{public}s pid=%{public}d',
      instanceId, this.context.applicationInfo.uid);
    AppStorage.setOrCreate<string>('gameInstanceId', instanceId);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.on('windowStageEvent', (data) => {
      plugin.sendWindowEvent(data);
    });
    windowStage.loadContent('pages/Game', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
