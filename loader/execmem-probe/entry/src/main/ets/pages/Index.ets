import { abilityAccessCtrl, bundleManager, common } from '@kit.AbilityKit';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
import probe from 'libhsl_exec_probe.so';
import { VARIANT_TAG, VARIANT_NOTE } from '../common/Variant';

@Entry
@Component
struct Index {
  @State result: string = '';
  @State permission: string = '';
  @State provision: string = '';
  @State copyStatus: string = '';
  private device: string =
    `${deviceInfo.productModel} · ${deviceInfo.osFullName} · sdk ${deviceInfo.sdkApiVersion}`;

  aboutToAppear(): void {
    this.run();
  }

  private run(): void {
    this.copyStatus = '';
    this.readBundle();
    this.checkPermission();
    this.result = probe.run();
  }

  private readBundle(): void {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.provision =
        `provision=${info.appInfo.appProvisionType} versionCode=${info.versionCode} ${info.versionName}`;
    } catch (error) {
      this.provision = 'provision query failed: ' + JSON.stringify(error);
    }
  }

  private checkPermission(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const manager = abilityAccessCtrl.createAtManager();
      const state = manager.checkAccessTokenSync(
        context.applicationInfo.accessTokenId,
        'ohos.permission.kernel.ALLOW_WRITABLE_CODE_MEMORY'
      );
      this.permission = state === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED
        ? 'ALLOW_WRITABLE_CODE_MEMORY granted=yes'
        : `ALLOW_WRITABLE_CODE_MEMORY granted=no (state=${state})`;
    } catch (error) {
      this.permission = 'Permission query failed: ' + JSON.stringify(error);
    }
  }

  private async copyReport(): Promise<void> {
    try {
      const report = `HSL strategy matrix ${VARIANT_TAG}\n${this.device}\n${this.provision}\n` +
        `${this.permission}\n${this.result}`;
      await pasteboard.getSystemPasteboard().setData(
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, report)
      );
      this.copyStatus = '已复制';
    } catch (error) {
      this.copyStatus = '复制失败，请截图';
    }
  }

  build() {
    Column() {
      Row() {
        Text(VARIANT_TAG).fontSize(18).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)
      }
      .width('100%').padding(12).backgroundColor('#1F3A93')

      Scroll() {
        Column({ space: 10 }) {
          Text(VARIANT_NOTE).fontSize(15).fontWeight(FontWeight.Medium)
          Text(this.device).fontSize(14).textAlign(TextAlign.Center)
          Text(this.provision).fontSize(14).textAlign(TextAlign.Center)
          Text(this.permission).fontSize(14).textAlign(TextAlign.Center)
          Text(this.result).fontSize(13).fontFamily('monospace').width('100%')
          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
            Button('复制结果').margin(4).onClick(() => { this.copyReport(); })
            Button('重新测试').margin(4).onClick(() => { this.run(); })
          }
          if (this.copyStatus.length > 0) {
            Text(this.copyStatus).fontSize(14)
          }
        }.width('100%').constraintSize({ maxWidth: 640 }).padding(16)
      }.layoutWeight(1)
    }
    .width('100%').height('100%')
  }
}
