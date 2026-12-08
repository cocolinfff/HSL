import probe from 'libhslprobe.so';
import { resourceManager } from '@kit.LocalizationKit';
import { common } from '@kit.AbilityKit';

@Entry
@Component
struct Index {
  @State result: string = 'idle';
  @State detail: string = '';
  @State report: string = '';
  @State running: boolean = false;
  context = this.getUIContext().getHostContext() as common.UIAbilityContext;
  resMgr: resourceManager.ResourceManager = this.context.resourceManager;

  // Deliberately NOT in aboutToAppear: the probe runs a full CoreCLR bring-up on
  // the UI thread, and doing that while the first frame is still pending is what
  // makes the system put up its own "not responding" sheet. The user starts it.
  private run(): void {
    if (this.running) {
      return;
    }
    this.running = true;
    this.result = 'running...';
    this.detail = '';
    this.report = '';
    try {
      probe.setResourceManager(this.resMgr);
      probe.setEnv(AppStorage.get<string>('probeEnv') ?? '');
      // runReport returns the resolved files dir, the return code and both log
      // tails, so nothing depends on guessing where the native side wrote.
      const text: string = probe.runReport();
      this.report = text;
      const first: string = text.split('\n')[0];
      this.result = first.startsWith('rc=49') ? 'PASS  coreclr + Harmony detour' : 'FAIL';
      this.detail = first;
    } catch (e) {
      this.result = 'THREW';
      this.detail = JSON.stringify(e);
    }
    this.running = false;
  }

  build() {
    Column() {
      Text('HSL Phase 0 — CoreCLR probe').fontSize(20).fontWeight(FontWeight.Bold)
        .margin({ top: 10 })
      Text('libcoreclr.so + libclrjit.so inside libs/ — no unpack, no ELF loader')
        .fontSize(11).fontColor('#888').margin({ top: 4, bottom: 8 })

      Text(this.result).fontSize(18)
        .fontColor(this.result.startsWith('PASS') ? '#2e7d32' : (this.result.startsWith('FAIL') ? '#c62828' : '#666'))
      Text(this.detail).fontSize(11).fontColor('#444').textAlign(TextAlign.Center)
        .padding({ left: 12, right: 12, top: 2, bottom: 6 })

      Button(this.running ? 'Running…' : (this.report.length > 0 ? 'Run again' : 'Run probe'),
        { type: ButtonType.Capsule })
        .onClick(() => this.run())
        .width(180).height(36).margin({ bottom: 6 })

      Scroll() {
        Text(this.report.length > 0 ? this.report : 'Tap Run probe — the report appears here.')
          .fontSize(10).fontFamily('monospace').width('100%')
      }
      .layoutWeight(1).width('100%').padding(6)
      .backgroundColor('#F2F2F2').borderRadius(6)
    }
    .width('100%').height('100%').padding(10)
  }
}
