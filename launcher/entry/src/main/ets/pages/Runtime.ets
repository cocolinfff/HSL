import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import {
  RuntimePack, InstallResult, listRuntimePacks, activeRuntimeId, setActiveRuntime,
  removeRuntimePack, installRuntimeZip, downloadRuntime
} from '../common/Runtime';
import { storeInit } from '../common/Store';
import {
  BG_ROOT, BG_TOP_GLOW, BG_DOCK, BG_CARD, BG_CARD_ALT, BG_INPUT, BORDER, BORDER_SOFT, BORDER_HI,
  FG, FG_SUB, DIM, ACCENT, ACCENT_SOFT, ACCENT_TEXT, BTN_SEC,
  OK, OK_SOFT, ERR, ERR_SOFT, INFO, INFO_SOFT, ProgressInfo, formatBytes, formatDateTime
} from '../common/Theme';

@Entry
@Component
struct RuntimePage {
  @State packs: RuntimePack[] = [];
  @State active: string = '';
  @State url: string = '';
  @State status: string = '';
  @State busy: boolean = false;
  @State progressPhase: string = '';
  @State progressDetail: string = '';
  @State progressPercent: number = -1;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    this.refresh();
  }

  onPageShow(): void {
    this.refresh();
  }

  private refresh(): void {
    this.packs = listRuntimePacks();
    this.active = activeRuntimeId();
  }

  private setProgress(info: ProgressInfo): void {
    this.progressPhase = info.phase;
    this.progressDetail = info.detail;
    this.progressPercent = info.percent;
    this.status = info.phase + ' · ' + info.detail;
  }

  private async importZip(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.zip'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      const fu = new fileUri.FileUri(uris[0]);
      await this.install(fu.path, 'import:' + fu.name);
    } catch (e) {
      this.status = '选择文件失败';
    }
  }

  private async install(zipPath: string, source: string): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.setProgress({ phase: '安装运行时', detail: '准备解压…', percent: -1 });
    const res: InstallResult = await installRuntimeZip(
      zipPath,
      source,
      (msg: string) => { this.status = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    this.busy = false;
    this.status = res.message;
    if (res.ok) {
      this.getUIContext().getPromptAction().showToast({ message: res.message });
    }
    this.refresh();
  }

  private async download(): Promise<void> {
    if (this.busy || this.url.trim().length === 0) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.busy = true;
    this.setProgress({ phase: '下载运行时', detail: '正在连接…', percent: -1 });
    const res: InstallResult = await downloadRuntime(
      ctx,
      this.url.trim(),
      (msg: string) => { this.status = msg; },
      (info: ProgressInfo) => { this.setProgress(info); }
    );
    this.busy = false;
    this.status = res.message;
    this.refresh();
  }

  @Builder
  packCard(p: RuntimePack) {
    Row() {
      Circle({ width: 9, height: 9 })
        .fill(p.id === this.active ? ACCENT : '#363F54')
        .margin({ right: 12 })

      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(p.id).fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('v' + p.version)
            .fontSize(11).fontColor(p.id === this.active ? ACCENT : FG_SUB)
            .backgroundColor(p.id === this.active ? ACCENT_SOFT : BG_CARD)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(5)
          if (p.id === this.active) {
            Text('使用中')
              .fontSize(10).fontColor(OK).backgroundColor(OK_SOFT)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(5)
          }
          Text(formatBytes(p.bytes))
            .fontSize(10).fontColor(INFO).backgroundColor(INFO_SOFT)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(5)
        }
        Text('安装于 ' + formatDateTime(p.installedAt))
          .fontSize(11).fontColor(DIM)
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)

      Row({ space: 8 }) {
        Button(p.id === this.active ? '当前' : '启用', { type: ButtonType.Normal })
          .backgroundColor(p.id === this.active ? BTN_SEC : ACCENT)
          .fontColor(p.id === this.active ? DIM : ACCENT_TEXT)
          .fontSize(12).height(32).borderRadius(8).padding({ left: 12, right: 12 })
          .enabled(p.id !== this.active)
          .onClick(() => {
            setActiveRuntime(p.id);
            this.refresh();
          })
        Button('删除', { type: ButtonType.Normal })
          .backgroundColor(ERR_SOFT).fontColor(ERR)
          .fontSize(12).height(32).borderRadius(8).padding({ left: 12, right: 12 })
          .onClick(() => {
            removeRuntimePack(p.id);
            this.refresh();
          })
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(12)
    .backgroundColor(p.id === this.active ? BG_CARD_ALT : BG_INPUT)
    .border({ width: 1, color: p.id === this.active ? BORDER_HI : BORDER })
  }

  build() {
    Column() {
      Row() {
        Text('运行时管理').fontSize(18).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(BTN_SEC).fontColor(FG_SUB).fontSize(12).height(32)
          .borderRadius(9).border({ width: 1, color: BORDER }).padding({ left: 14, right: 14 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(56)
      .padding({ left: 20, right: 20 })
      .backgroundColor(BG_DOCK)
      .border({ width: { bottom: 1 }, color: BORDER })

      Scroll() {
        Column({ space: 14 }) {
          Column({ space: 12 }) {
            Text('安装运行时包').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold)
            Row({ space: 10 }) {
              TextInput({ text: this.url, placeholder: '输入运行时 .zip 链接（https://…）' })
                .layoutWeight(1).height(38).backgroundColor(BG_INPUT).fontColor(FG).fontSize(12)
                .placeholderColor(DIM).borderRadius(8).border({ width: 1, color: BORDER_SOFT })
                .onChange((v: string) => { this.url = v; })
              Button('下载安装', { type: ButtonType.Normal })
                .backgroundColor(ACCENT).fontColor(ACCENT_TEXT).fontWeight(FontWeight.Medium)
                .fontSize(12).height(38).borderRadius(8).padding({ left: 14, right: 14 })
                .enabled(!this.busy && this.url.trim().length > 0)
                .onClick(() => { this.download(); })
              Button('本地 .zip', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG)
                .fontSize(12).height(38).borderRadius(8).border({ width: 1, color: BORDER_SOFT })
                .padding({ left: 14, right: 14 })
                .enabled(!this.busy)
                .onClick(() => { this.importZip(); })
            }.width('100%')

            if (this.busy) {
              Column({ space: 6 }) {
                Row() {
                  Text(this.progressPhase).fontSize(12).fontColor(ACCENT).fontWeight(FontWeight.Medium)
                  Blank()
                  Text(this.progressPercent >= 0 ? (this.progressPercent.toString() + '%') : '处理中…')
                    .fontSize(12).fontColor(FG_SUB)
                }.width('100%')
                Progress({
                  value: this.progressPercent >= 0 ? this.progressPercent : 35,
                  total: 100,
                  type: ProgressType.Linear
                })
                  .width('100%').height(5).color(ACCENT).backgroundColor('#1E2536')
                  .style({ strokeWidth: 5, enableSmoothEffect: true })
                Text(this.progressDetail).fontSize(11).fontColor(DIM)
              }
              .width('100%').padding(12).borderRadius(10).backgroundColor(BG_INPUT)
            } else if (this.status.length > 0) {
              Text(this.status)
                .fontSize(12)
                .fontColor(FG_SUB)
                .padding(10)
                .width('100%')
                .borderRadius(8)
                .backgroundColor(BG_INPUT)
            }
          }
          .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
          .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

          Column({ space: 10 }) {
            Text('已安装 (' + this.packs.length.toString() + ')')
              .fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold)

            if (this.packs.length === 0) {
              Text('未安装外部运行时包，当前使用内置运行时。').fontSize(12).fontColor(DIM).padding(10)
            } else {
              ForEach(this.packs, (p: RuntimePack) => {
                this.packCard(p)
              }, (p: RuntimePack) => p.id + '_' + p.installedAt.toString())
            }
          }
          .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
          .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)
        }
        .padding(20)
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .linearGradient({
      angle: 180,
      colors: [[BG_TOP_GLOW, 0.0], [BG_ROOT, 0.35], [BG_ROOT, 1.0]]
    })
  }
}
