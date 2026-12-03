import probe from 'libhslprobe.so';
import { resourceManager } from '@kit.LocalizationKit';
import { common } from '@kit.AbilityKit';

@Entry
@Component
struct Index {
  @State result: string = 'idle';
  @State detail: string = '';
  @State running: boolean = false;
  context = this.getUIContext().getHostContext() as common.UIAbilityContext;
  resMgr: resourceManager.ResourceManager = this.context.resourceManager;

  aboutToAppear(): void {
    this.run();
  }

  private run(): void {
    if (this.running) {
      return;
    }
    this.running = true;
    this.result = 'running...';
    this.detail = 'files/probe.log + hilog tag HslProbe';
    try {
      probe.setResourceManager(this.resMgr);
      probe.setEnv(AppStorage.get<string>('probeEnv') ?? '');
      const rc: number = probe.runProbe();
      this.result = rc === 49 ? 'PASS  coreclr + Harmony detour' : ('FAIL  rc=' + rc);
      this.detail = rc === 49
        ? 'CoreCLR initialized, JIT ran, Harmony prefix/postfix hit.'
        : 'Read files/probe.log and files/stderr.log (hdc pull) for the failing stage.';
    } catch (e) {
      this.result = 'THREW';
      this.detail = JSON.stringify(e);
    }
    this.running = false;
  }

  build() {
    Column() {
      Text('HSL Phase 0 — CoreCLR probe').fontSize(28).fontWeight(FontWeight.Bold)
      Text('libcoreclr.so (JIT) + 0Harmony detour inside the OHOS sandbox')
        .fontSize(15).fontColor('#888').margin({ top: 8, bottom: 28 })

      Text(this.result).fontSize(24)
        .fontColor(this.result.startsWith('PASS') ? '#2e7d32' : (this.result.startsWith('FAIL') ? '#c62828' : '#666'))
        .margin({ bottom: 12 })
      Text(this.detail).fontSize(13).fontColor('#888').textAlign(TextAlign.Center).padding({ left: 24, right: 24 })

      Button(this.running ? 'Running…' : 'Run again', { type: ButtonType.Capsule })
        .onClick(() => this.run())
        .width(240).height(48).margin({ top: 28 })
    }
    .width('100%').height('100%')
    .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }
}
