import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  importGameFolder, ImportResult, storeInit, filesDir, mkdirp, removeTree, exists,
  createInstance, loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import {
  BG_ROOT, BG_DOCK, BG_CARD, BG_INPUT, BORDER, BORDER_HI,
  FG, FG_SUB, DIM, ACCENT, ACCENT_SOFT, ACCENT_TEXT, BTN_SEC,
  OK, OK_SOFT, WARN, WARN_SOFT, formatBytes
} from '../common/Theme';

@Entry
@Component
struct Import {
  @State pickedPath: string = '';
  @State displayName: string = 'Slay the Spire 2';
  @State status: string = '请选择包含 SlayTheSpire2.pck 的游戏目录或 zip 压缩包';
  @State busy: boolean = false;
  @State found: boolean = false;
  @State pckSize: number = 0;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
  }

  aboutToDisappear(): void {
    // A 2 GB extraction must not outlive the import screen.
    this.cleanupTmp();
  }

  // Anything under filesDir/import-tmp belongs to this screen; safe to drop.
  private cleanupTmp(): void {
    const base: string = filesDir() + '/import-tmp';
    const p: string = this.pickedPath;
    if (p.length > base.length && p.startsWith(base)) {
      removeTree(p);
      this.pickedPath = '';
    }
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
      this.cleanupTmp();
      this.status = '正在解压 zip（约 2 GB 的包需要几分钟）…';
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
    const p: string = this.pickedPath.trim();
    if (p.length === 0) {
      return;
    }
    try {
      let root: string = p;
      let pck: string = root + '/SlayTheSpire2.pck';
      if (!exists(pck)) {
        // zips often carry a single top-level folder.
        let dirs: string[] = [];
        try {
          dirs = fs.listFileSync(root);
        } catch (e) {
        }
        for (let i = 0; i < dirs.length; i++) {
          const sub: string = root + '/' + dirs[i];
          try {
            if (exists(sub + '/SlayTheSpire2.pck')) {
              root = sub;
              pck = sub + '/SlayTheSpire2.pck';
              break;
            }
          } catch (e) {
          }
        }
      }
      this.found = exists(pck);
      if (this.found) {
        this.pickedPath = root;
        this.pckSize = fs.statSync(pck).size;
        this.status = '已识别 SlayTheSpire2.pck (' + formatBytes(this.pckSize) + ')';
      } else {
        this.pckSize = 0;
        this.status = '当前目录下未找到 SlayTheSpire2.pck';
      }
    } catch (e) {
      this.found = false;
      this.pckSize = 0;
      this.status = '当前目录下未找到 SlayTheSpire2.pck 或无法直接读取';
    }
  }

  private async doImport(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    const res: ImportResult = await importGameFolder(this.pickedPath.trim(), this.displayName.trim(), (msg: string) => {
      this.status = msg;
    });
    this.busy = false;
    this.cleanupTmp();
    if (!res.ok) {
      this.status = res.message;
      return;
    }
    this.status = '导入成功';
    if (res.version !== undefined) {
      const settings = loadLauncherSettings();
      const inst = createInstance(res.version.name, res.version.id, settings.defaultRenderScale);
      settings.selectedInstanceId = inst.id;
      saveLauncherSettings(settings);
    }
    this.getUIContext().getPromptAction().showToast({ message: '游戏本体导入成功' });
    router.back();
  }

  build() {
    Column() {
      Row() {
        Column() {
          Text('导入游戏本体').fontSize(20).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('复制 SlayTheSpire2.pck 与托管程序集到启动器版本库，不改动原始文件').fontSize(12).fontColor(DIM).margin({ top: 2 })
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
            Text('1. 选择游戏来源').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold)
            Row({ space: 12 }) {
              Button('选择游戏文件夹', { type: ButtonType.Normal })
                .backgroundColor(ACCENT).fontColor(ACCENT_TEXT).fontWeight(FontWeight.Medium)
                .height(42).borderRadius(9).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickFolder(); })
              Button('选择 .zip 压缩包', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG)
                .height(42).borderRadius(9).border({ width: 1, color: BORDER }).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickZip(); })
            }.width('100%')

            Text('或直接填写设备路径').fontSize(12).fontColor(DIM).margin({ top: 4 })
            Row({ space: 8 }) {
              TextInput({ text: this.pickedPath, placeholder: '/storage/Users/currentUser/Download/SlayTheSpire2' })
                .layoutWeight(1).height(40).backgroundColor(BG_INPUT).fontColor(FG)
                .placeholderColor(DIM).borderRadius(8).border({ width: 1, color: BORDER })
                .onChange((v: string) => { this.pickedPath = v; })
              Button('扫描目录', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG).height(40).borderRadius(8)
                .border({ width: 1, color: BORDER }).padding({ left: 14, right: 14 })
                .onClick(() => this.scan())
            }.width('100%')
          }
          .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
          .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

          Column({ space: 12 }) {
            Row() {
              Text('2. 确认版本信息与导入').fontSize(15).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
              if (this.found) {
                Text('已就绪 · ' + formatBytes(this.pckSize))
                  .fontSize(11).fontColor(OK).backgroundColor(OK_SOFT)
                  .padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(6)
              }
            }.width('100%')

            if (this.pickedPath.length > 0) {
              Text('来源路径: ' + this.pickedPath)
                .fontSize(12).fontColor(FG_SUB).wordBreak(WordBreak.BREAK_ALL)
                .padding(10).width('100%').borderRadius(8).backgroundColor(BG_INPUT)
            }

            Text('版本显示名称').fontSize(12).fontColor(DIM)
            TextInput({ text: this.displayName, placeholder: '例如：Slay the Spire 2 (Steam)' })
              .height(40).backgroundColor(BG_INPUT).fontColor(FG)
              .placeholderColor(DIM).borderRadius(8).border({ width: 1, color: BORDER })
              .onChange((v: string) => { this.displayName = v; })

            Text(this.status)
              .fontSize(12)
              .fontColor(this.found ? OK : (this.busy ? ACCENT : DIM))
              .padding(10)
              .width('100%')
              .borderRadius(8)
              .backgroundColor(BG_INPUT)

            Button(this.busy ? '正在导入游戏本体…' : '开始导入并创建实例', { type: ButtonType.Capsule })
              .backgroundColor(this.found && !this.busy ? ACCENT : '#323746')
              .fontColor(this.found && !this.busy ? ACCENT_TEXT : DIM)
              .fontWeight(FontWeight.Bold)
              .width('100%').height(44)
              .enabled(this.found && !this.busy)
              .onClick(() => { this.doImport(); })
          }
          .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
          .border({ width: 1, color: this.found ? BORDER_HI : BORDER }).alignItems(HorizontalAlign.Start)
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
