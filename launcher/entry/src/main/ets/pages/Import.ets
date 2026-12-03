import { common } from '@kit.AbilityKit';
import { picker, fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { router } from '@kit.ArkUI';
import {
  importGameFolder, importPckFile, ImportResult, storeInit, sandboxRoot,
  mkdirp, removeTree, locateGameRoot, findGamePckInDir,
  findInstance, listInstances, createInstance, saveInstance,
  loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import {
  BG_ROOT, BG_TOP_GLOW, BG_DOCK, BG_CARD, BG_INPUT, BORDER, BORDER_SOFT, BORDER_HI,
  FG, FG_SUB, DIM, ACCENT, ACCENT_TEXT, BTN_SEC, OK, OK_SOFT,
  ProgressInfo, formatBytes
} from '../common/Theme';

@Entry
@Component
struct Import {
  @State pickedPath: string = '';
  @State pickedIsFile: boolean = false;
  @State displayName: string = 'Slay the Spire 2';
  @State status: string = '选择游戏目录、.pck 文件或 .zip 压缩包';
  @State busy: boolean = false;
  @State progressPhase: string = '';
  @State progressDetail: string = '';
  @State progressPercent: number = -1;
  @State found: boolean = false;
  @State pckSize: number = 0;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
  }

  aboutToDisappear(): void {
    this.cleanupTmp();
  }

  private cleanupTmp(): void {
    const base: string = sandboxRoot() + '/import-tmp';
    const p: string = this.pickedPath;
    if (p.length > base.length && p.startsWith(base)) {
      removeTree(p);
      this.pickedPath = '';
    }
  }

  private setProgress(info: ProgressInfo): void {
    this.progressPhase = info.phase;
    this.progressDetail = info.detail;
    this.progressPercent = info.percent;
    this.status = info.phase + ' · ' + info.detail;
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
      this.pickedIsFile = false;
      this.pickedPath = new fileUri.FileUri(uris[0]).path;
      this.scan();
    } catch (e) {
      this.status = '选择目录失败';
    }
  }

  private async pickPck(): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.pck'];
      const uris: string[] = await p.select(opt);
      if (uris.length === 0) {
        return;
      }
      const fu = new fileUri.FileUri(uris[0]);
      this.pickedIsFile = true;
      this.pickedPath = uris[0];
      if (fu.name.toLowerCase().indexOf('diet') >= 0) {
        this.displayName = 'Slay the Spire 2 (Diet)';
      } else {
        this.displayName = 'Slay the Spire 2';
      }
      try {
        const f: fs.File = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
        try {
          this.pckSize = fs.statSync(f.fd).size;
        } finally {
          fs.closeSync(f.fd);
        }
        this.found = this.pckSize > 0;
        this.status = this.found ? ('已选择 ' + fu.name + ' (' + formatBytes(this.pckSize) + ')') : 'PCK 文件为空';
      } catch (se) {
        this.found = true;
        this.pckSize = 0;
        this.status = '已选择 ' + fu.name;
      }
    } catch (e) {
      this.status = '选择 PCK 失败';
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
      this.pickedIsFile = false;
      this.cleanupTmp();
      this.setProgress({ phase: '解压中', detail: '正在解压压缩包…', percent: -1 });
      const tmp: string = sandboxRoot() + '/import-tmp/' + Date.now().toString(36);
      mkdirp(tmp);
      await zlib.decompressFile(uris[0], tmp);
      this.pickedPath = tmp;
      this.busy = false;
      this.scan();
    } catch (e) {
      this.busy = false;
      this.status = '解压失败';
    }
  }

  private scan(): void {
    const p: string = this.pickedPath.trim();
    if (p.length === 0) {
      return;
    }
    this.pickedIsFile = false;
    try {
      const root: string = locateGameRoot(p);
      if (root.length > 0) {
        const pck: string = findGamePckInDir(root);
        this.pickedPath = root;
        this.found = pck.length > 0;
        this.pckSize = this.found ? fs.statSync(pck).size : 0;
        if (pck.toLowerCase().indexOf('diet') >= 0) {
          this.displayName = 'Slay the Spire 2 (Diet)';
        }
        this.status = '已识别游戏包 (' + formatBytes(this.pckSize) + ')';
      } else {
        this.found = false;
        this.pckSize = 0;
        this.status = '未找到 SlayTheSpire2.pck';
      }
    } catch (e) {
      this.found = false;
      this.pckSize = 0;
      this.status = '无法读取该目录';
    }
  }

  private bindVersion(versionId: string): void {
    const settings = loadLauncherSettings();
    let inst = settings.selectedInstanceId.length > 0 ? findInstance(settings.selectedInstanceId) : undefined;
    if (inst === undefined) {
      const all = listInstances();
      inst = all.length > 0 ? all[0] : createInstance('默认配置', versionId, settings.defaultRenderScale);
    }
    inst.versionId = versionId;
    saveInstance(inst);
    settings.selectedInstanceId = inst.id;
    saveLauncherSettings(settings);
  }

  private async doImport(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    let res: ImportResult;
    if (this.pickedIsFile) {
      res = await importPckFile(
        this.pickedPath.trim(),
        this.displayName.trim(),
        (msg: string) => { this.status = msg; },
        (info: ProgressInfo) => { this.setProgress(info); }
      );
    } else {
      res = await importGameFolder(
        this.pickedPath.trim(),
        this.displayName.trim(),
        (msg: string) => { this.status = msg; },
        (info: ProgressInfo) => { this.setProgress(info); }
      );
    }
    this.busy = false;
    this.cleanupTmp();
    if (!res.ok) {
      this.status = res.message;
      return;
    }
    if (res.version !== undefined) {
      this.bindVersion(res.version.id);
    }
    this.getUIContext().getPromptAction().showToast({ message: '游戏包导入成功' });
    router.back();
  }

  build() {
    Column() {
      Row() {
        Text('导入游戏包').fontSize(18).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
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
            Text('选择来源').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold)
            Row({ space: 10 }) {
              Button('选择 .pck 文件', { type: ButtonType.Normal })
                .backgroundColor(ACCENT).fontColor(ACCENT_TEXT).fontWeight(FontWeight.Medium)
                .height(40).borderRadius(9).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickPck(); })
              Button('选择 .zip 压缩包', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG)
                .height(40).borderRadius(9).border({ width: 1, color: BORDER_SOFT }).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickZip(); })
              Button('选择文件夹', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG)
                .height(40).borderRadius(9).border({ width: 1, color: BORDER_SOFT }).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickFolder(); })
            }.width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.pickedPath, placeholder: '或直接输入目录路径' })
                .layoutWeight(1).height(38).backgroundColor(BG_INPUT).fontColor(FG)
                .placeholderColor(DIM).fontSize(12).borderRadius(8).border({ width: 1, color: BORDER })
                .onChange((v: string) => { this.pickedPath = v; })
              Button('扫描', { type: ButtonType.Normal })
                .backgroundColor(BTN_SEC).fontColor(FG).fontSize(12).height(38).borderRadius(8)
                .border({ width: 1, color: BORDER }).padding({ left: 14, right: 14 })
                .onClick(() => this.scan())
            }.width('100%')
          }
          .width('100%').padding(16).borderRadius(14).backgroundColor(BG_CARD)
          .border({ width: 1, color: BORDER }).alignItems(HorizontalAlign.Start)

          Column({ space: 12 }) {
            Row() {
              Text('确认导入').fontSize(14).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
              if (this.found && this.pckSize > 0) {
                Text('已就绪 · ' + formatBytes(this.pckSize))
                  .fontSize(11).fontColor(OK).backgroundColor(OK_SOFT)
                  .padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(6)
              }
            }.width('100%')

            TextInput({ text: this.displayName, placeholder: '版本名称' })
              .height(38).backgroundColor(BG_INPUT).fontColor(FG).fontSize(13)
              .placeholderColor(DIM).borderRadius(8).border({ width: 1, color: BORDER })
              .onChange((v: string) => { this.displayName = v; })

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
            } else {
              Text(this.status)
                .fontSize(12)
                .fontColor(this.found ? OK : DIM)
                .padding(10)
                .width('100%')
                .borderRadius(8)
                .backgroundColor(BG_INPUT)
            }

            Button(this.busy ? '导入中…' : '开始导入', { type: ButtonType.Capsule })
              .backgroundColor(this.found && !this.busy ? ACCENT : '#242B3B')
              .fontColor(this.found && !this.busy ? ACCENT_TEXT : DIM)
              .fontWeight(FontWeight.Bold)
              .width('100%').height(42)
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
    .linearGradient({
      angle: 180,
      colors: [[BG_TOP_GLOW, 0.0], [BG_ROOT, 0.35], [BG_ROOT, 1.0]]
    })
  }
}
