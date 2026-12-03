import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { importGameFolder, ImportResult, storeInit, filesDir, mkdirp, createInstance } from '../common/Store';

const BG: string = '#0E0F13';
const CARD: string = '#171922';
const FG: string = '#E8E9EE';
const DIM: string = '#8A8F9E';
const ACCENT: string = '#C9A227';

@Entry
@Component
struct Import {
  @State pickedPath: string = '';
  @State displayName: string = 'Slay the Spire 2';
  @State status: string = '选择游戏文件夹（含 SlayTheSpire2.pck）或 zip 包';
  @State busy: boolean = false;
  @State found: boolean = false;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
  }

  private async pickFolder(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FOLDER;
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      this.pickedPath = new fileUri.FileUri(uris[0]).path;
      this.scan();
    } catch (e) {
      this.status = '选择目录失败: ' + JSON.stringify(e);
    }
  }

  private async pickZip(): Promise<void> {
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
      this.busy = true;
      this.status = '解压 zip（2 GB 级的包需要几分钟）…';
      const tmp: string = filesDir() + '/import-tmp/' + Date.now().toString(36);
      mkdirp(tmp);
      await zlib.decompressFile(uris[0], tmp);
      this.pickedPath = tmp;
      this.busy = false;
      this.scan();
    } catch (e) {
      this.busy = false;
      this.status = '解压失败: ' + JSON.stringify(e);
    }
  }

  private scan(): void {
    const p: string = this.pickedPath;
    if (p.length === 0) {
      return;
    }
    try {
      const pck: string = p + '/SlayTheSpire2.pck';
      this.found = fs.accessSync(pck);
      this.status = this.found
        ? ('找到 PCK ' + (fs.statSync(pck).size / 1e9).toFixed(2) + ' GB')
        : '该目录下没有 SlayTheSpire2.pck（可在上一层或子目录中）';
    } catch (e) {
      this.found = false;
      this.status = '无法读取: ' + JSON.stringify(e);
    }
  }

  private async doImport(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    const res: ImportResult = await importGameFolder(this.pickedPath, this.displayName, (msg: string) => {
      this.status = msg;
    });
    this.busy = false;
    if (!res.ok) {
      this.status = res.message;
      return;
    }
    this.status = '导入成功';
    if (res.version !== undefined) {
      createInstance(res.version.name, res.version.id);
    }
    this.getUIContext().getPromptAction().showToast({ message: '导入成功' });
    router.back();
  }

  build() {
    Column() {
      Row() {
        Text('导入游戏').fontSize(24).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('返回').backgroundColor('#2A2E3A').fontColor(FG).height(36)
          .onClick(() => router.back())
      }
      .width('100%').padding({ left: 22, right: 22, top: 16, bottom: 10 })

      Scroll() {
        Column() {
          Text('启动器不修改游戏文件：导入会把 PCK（以及 sts2.dll 等托管程序集）复制到本应用数据区，' +
            '新目录结构见 versions/<id>/。导入一次即可在多个实例间复用。')
            .fontSize(13).fontColor(DIM).margin({ bottom: 18 })

          Row() {
            Button('选择游戏文件夹', { type: ButtonType.Capsule })
              .backgroundColor(ACCENT).fontColor('#111').height(44).layoutWeight(1)
              .onClick(() => { this.pickFolder(); })
            Button('选择 zip', { type: ButtonType.Capsule })
              .backgroundColor('#2A2E3A').fontColor(FG).height(44).layoutWeight(1).margin({ left: 10 })
              .onClick(() => { this.pickZip(); })
          }.width('100%')

          Text('或直接输入设备上的路径').fontSize(12).fontColor(DIM).margin({ top: 18, bottom: 6 })
          Row() {
            TextInput({ text: this.pickedPath, placeholder: '/storage/Users/currentUser/Download/SlayTheSpire2' })
              .layoutWeight(1).height(44).backgroundColor(CARD).fontColor(FG)
              .onChange((v: string) => { this.pickedPath = v; })
            Button('扫描').backgroundColor('#2A2E3A').fontColor(FG).height(44)
              .margin({ left: 8 }).onClick(() => this.scan())
          }.width('100%')

          if (this.pickedPath.length > 0) {
            Column() {
              Text('来源: ' + this.pickedPath).fontSize(12).fontColor(DIM).margin({ bottom: 10 })
                .wordBreak(WordBreak.BREAK_ALL)
              TextInput({ text: this.displayName, placeholder: '版本名称' })
                .height(44).backgroundColor('#101218').fontColor(FG)
                .onChange((v: string) => { this.displayName = v; })
              Text(this.status).fontSize(13).fontColor(this.found ? '#81C784' : DIM)
                .margin({ top: 10 }).width('100%')
            }
            .alignItems(HorizontalAlign.Start).padding(16).borderRadius(12)
            .backgroundColor(CARD).width('100%').margin({ top: 18 })

            Button(this.busy ? '复制中…' : '开始导入', { type: ButtonType.Capsule })
              .backgroundColor(this.found && !this.busy ? ACCENT : '#3A3E4A')
              .fontColor(this.found && !this.busy ? '#111' : DIM)
              .width('100%').height(48).margin({ top: 18 })
              .enabled(this.found && !this.busy)
              .onClick(() => { this.doImport(); })
          } else {
            Text(this.status).fontSize(13).fontColor(DIM).margin({ top: 22 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 22, right: 22, top: 8, bottom: 28 })
      }
      .layoutWeight(1).scrollBar(BarState.Off)
    }
    .width('100%').height('100%').backgroundColor(BG)
  }
}
