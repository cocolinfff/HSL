import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  RuntimePack, InstallResult, listRuntimePacks, activeRuntimeId, setActiveRuntime,
  removeRuntimePack, installRuntimeZip, downloadRuntime, runtimeDir
} from '../common/Runtime';
import { storeInit } from '../common/Store';

const BG: string = '#0E0F13';
const CARD: string = '#171922';
const FG: string = '#E8E9EE';
const DIM: string = '#8A8F9E';
const ACCENT: string = '#C9A227';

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
      const path: string = new fileUri.FileUri(uris[0]).path;
      await this.install(path, 'import:' + new fileUri.FileUri(uris[0]).name);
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
    if (this.busy || this.url.length === 0) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.busy = true;
    this.status = '下载中…';
    const res: InstallResult = await downloadRuntime(ctx, this.url.trim(), (msg: string) => {
      this.status = msg;
    });
    this.busy = false;
    this.status = res.message;
    this.refresh();
  }

  @Builder
  packCard(p: RuntimePack) {
    Column() {
      Row() {
        Column() {
          Text(p.id + (p.id === this.active ? '   · 当前' : ''))
            .fontSize(17).fontColor(p.id === this.active ? ACCENT : FG)
          Text('v' + p.version + '  ·  ' + (p.bytes / 1e6).toFixed(1) + ' MB  ·  ' + p.source)
            .fontSize(12).fontColor(DIM).margin({ top: 4 }).wordBreak(WordBreak.BREAK_ALL)
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)
        Button('使用').backgroundColor(p.id === this.active ? '#2A2E3A' : ACCENT)
          .fontColor(p.id === this.active ? DIM : '#111').height(36).width(72)
          .enabled(p.id !== this.active)
          .onClick(() => {
            setActiveRuntime(p.id);
            this.refresh();
          })
        Button('删除').backgroundColor('#3A2326').fontColor('#FF8A80')
          .height(36).width(64).margin({ left: 8 })
          .onClick(() => {
            removeRuntimePack(p.id);
            this.refresh();
          })
      }
      .width('100%')
    }
    .padding(16).borderRadius(12).backgroundColor(CARD).width('100%').margin({ bottom: 10 })
  }

  build() {
    Column() {
      Row() {
        Text('游戏运行时').fontSize(24).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('返回').backgroundColor('#2A2E3A').fontColor(FG).height(36)
          .onClick(() => router.back())
      }
      .width('100%').padding({ left: 22, right: 22, top: 16, bottom: 6 })

      Scroll() {
        Column() {
          Text('运行时是数据，不是安装包：引擎 / CoreCLR / 原生库以 runtime pack（zip）形式' +
            '放在应用数据区，逐文件校验后才会启用。启动器更新不需要重下运行时。')
            .fontSize(13).fontColor(DIM).margin({ bottom: 16 })

          Row() {
            TextInput({ text: this.url, placeholder: 'https://…/runtime-sts2.zip' })
              .layoutWeight(1).height(44).backgroundColor(CARD).fontColor(FG)
              .onChange((v: string) => { this.url = v; })
            Button('下载', { type: ButtonType.Capsule })
              .backgroundColor(ACCENT).fontColor('#111').height(44).width(88)
              .margin({ left: 8 })
              .enabled(!this.busy)
              .onClick(() => { this.download(); })
          }.width('100%')

          Row() {
            Button('导入 runtime pack (.zip)', { type: ButtonType.Capsule })
              .backgroundColor('#2A2E3A').fontColor(FG).height(44).layoutWeight(1)
              .enabled(!this.busy)
              .onClick(() => { this.importZip(); })
          }.width('100%').margin({ top: 10 })

          Text(this.busy ? this.status : (this.status.length > 0 ? this.status : ' '))
            .fontSize(12).fontColor(this.busy ? ACCENT : DIM)
            .margin({ top: 10, bottom: 6 }).width('100%')

          Text('调试通道：TCP 48700（无 UI，HSL/scripts/push_runtime.py）')
            .fontSize(11).fontColor('#5E6370').margin({ bottom: 18 })

          if (this.packs.length === 0) {
            Text('尚未安装任何运行时').fontSize(14).fontColor(DIM).margin({ top: 20 })
          } else {
            ForEach(this.packs, (p: RuntimePack) => {
              this.packCard(p)
            }, (p: RuntimePack) => p.id + p.installedAt.toString())
          }
        }
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 22, right: 22, top: 8, bottom: 30 })
      }
      .layoutWeight(1).scrollBar(BarState.Off)
    }
    .width('100%').height('100%').backgroundColor(BG)
  }
}
