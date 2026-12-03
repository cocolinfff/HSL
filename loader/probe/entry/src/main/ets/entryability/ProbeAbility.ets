import { UIAbility, Want, AbilityConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x3201;
const TAG: string = 'HslProbeAbility';

export default class ProbeAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // `aa start ... --ps probeEnv "K=V;K=V"` lets the host sweep runtime knobs
    // without reinstalling the HAP.
    const spec: string = (want.parameters?.['probeEnv'] as string) ?? '';
    AppStorage.setOrCreate<string>('probeEnv', spec);
    hilog.info(DOMAIN, TAG, 'onCreate env=%{public}s', spec);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
