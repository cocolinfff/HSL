import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import {
  RuntimePack, InstallResult, listRuntimePacks, activeRuntimeId, setActiveRuntime,
  removeRuntimePack, installRuntimeZip, downloadRuntime
} from '../common/Runtime';
import { storeInit } from '../common/Store';
import {
  BG_ROOT, BG_DOCK, BG_CARD, BG_CARD_ALT, BG_INPUT, BORDER, BORDER_HI,
  FG, FG_SUB, DIM, ACCENT, ACCENT_SOFT, ACCENT_TEXT, BTN_SEC,
  OK, OK_SOFT, ERR, ERR_SOFT, INFO, INFO_SOFT, formatBytes, formatDateTime
} from '../common/Theme';

@Entry
@Component
struct RuntimePage {
  @State packs: RuntimePack[] = [];
  @State active: string = '';
  @State url: string = '';
  @State status: string = '';
  @State busy: boolean = false;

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
      this.status = '选择文件失败: ' + JSON.stringify(e);
    }
  }

  private async install(zipPath: string, source: string): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.status = '准备安装…';
    const res: InstallResult = await installRuntimeZip(zipPath, source, (msg: string) => {
      this.status = msg;
    });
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
    this.status = '连接服务器下载中…';
    const res: InstallResult = await downloadRuntime(ctx, this.url.trim(), (msg: string) => {
      this.status = msg;
    });
    this.busy = false;
    this.status = res.message;
    this.refresh();
  }

  @Builder
  packCard(p: RuntimePack) {
    Row() {
      Circle({ width: 10, height: 10 })
        .fill(p.id === this.active ? ACCENT : '#363E52')
        .margin({ right: 12 })

      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(p.id).fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('v' + p.version)
            .fontSize(11).fontColor(p.id === this.active ? ACCENT : FG_SUB)
            .backgroundColor(p.id === this.active ? ACCENT_SOFT : BG_CARD)
            .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(6)
          if (p.id === this.active) {
            Text('当前激活')
              .fontSize(11).fontColor(OK).backgroundColor(OK_SOFT)
              .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(6)
          }
          Text(formatBytes(p.bytes))
            .fontSize(11).fontColor(INFO).backgroundColor(INFO_SOFT)
            .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(6)
        }
        Text('来源: ' + p.source + '  ·  安装于 ' + formatDateTime(p.installedAt) +
          (p.entry.length > 0 ? ('  ·  入口: ' + p.entry) : ''))
          .fontSize(11).fontColor(DIM).wordBreak(WordBreak.BREAK_ALL)
      }
      .alignItems(HorizontalAlign.Start).layoutWeight(1)

      Row({ space: 8 }) {
        Button(p.id === this.active ? '已使用' : '设为当前', { type: ButtonType.Normal })
          .backgroundColor(p.id === this.active ? BTN_SEC : ACCENT)
          .fontColor(p.id === this.active ? DIM : ACCENT_TEXT)
          .fontSize(12).height(34).borderRadius(8).padding({ left: 12, right: 12 })
          .enabled(p.id !== this.active)
          .onClick(() => {
            setActiveRuntime(p.id);
            this.refresh();
          })
        Button('删除', { type: ButtonType.Normal })
          .backgroundColor(ERR_SOFT).fontColor(ERR)
          .fontSize(12).height(34).borderRadius(8).padding({ left: 12, right: 12 })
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
        Column() {
          Text('运行时包管理与安装').fontSize(20).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('支持本地 .zip 导入、HTTP(S) 下载及 TCP 48700 局域网推送').fontSize(12).fontColor(DIM).margin({ top: 2 })
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        Button('返回启动器', { type: ButtonType.Normal })
          .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(34)
          .borderRadius(9).border({ width: 1, color: BORDER }).padding({ left: 14, right: 14 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(62)
      .padding({ left: 20, right: 20 })
      .backgroundColor(BG_DOCK)
      .border({ width: { bottom: 1 }, color: BORDER })

      Scroll() {
        Column({ space: 16 }) {
          Column({ space: 12 }) {
            Text('安装新的 Runtime Pack').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
            Text('运行时以数据 zip 包形式存储在应用数据区，解压后会按 runtime.json 逐文件校验 SHA-256。升级启动器壳不会覆盖运行时。')
              .fontSize(12).fontColor(FG_SUB).lineHeight(18)

            Row({ space: 10 }) {
              TextInput({ text: this.url, placeholder: 'https://…/runtime-sts2-dev.zip' })
                .layoutWeight(1).height(40).backgroundColor(BG_INPUT).fontColor(FG)
                .placeholderColor(DIM).borderRadius(8).border({ width: 1, color: BORDER })
                .onChange((v: string) => { this.url = v; })
              Button('从 URL 下载安装', { type: ButtonType.Normal })
                .backgroundColor(ACCENT).fontColor(ACCENT_TEXT).fontWeight(FontWeight.Medium)
                .height(40).borderRadius(8).padding({ left: 16, right: 16 })
                .enabled(!this.busy && this.url.trim().length > 0)
                .onClick(() => { this.download(); })
              Button('导入本地 .zip', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG)
                .height(40).borderRadius(8).border({ width: 1, color: BORDER })
                .padding({ left: 16, right: 16 })
                .enabled(!this.busy)
                .onClick(() => { this.importZip(); })
            }.width('100%')

            if (this.status.length > 0) {
              Text(this.status)
                .fontSize(12)
                .fontColor(this.busy ? ACCENT : FG_SUB)
                .padding(10)
                .width('100%')
                .borderRadius(8)
                .backgroundColor(BG_INPUT)
            }
          }
          .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
          .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

          Column({ space: 10 }) {
            Row() {
              Text('已安装的运行时包 (' + this.packs.length.toString() + ')')
                .fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
              Text('安装后在一级主页可直接切换').fontSize(11).fontColor(DIM)
            }.width('100%')

            if (this.packs.length === 0) {
              Text('尚未安装任何外部运行时包。').fontSize(13).fontColor(DIM).padding(14)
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
    .backgroundColor(BG_ROOT)
  }
}
