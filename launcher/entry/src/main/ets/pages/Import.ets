import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { picker, fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { router } from '@kit.ArkUI';
import {
  importGameFolder, importPckFile, ImportResult, storeInit, sandboxRoot,
  mkdirp, removeTree, locateGameRoot, findGamePckInDir, fileSizeNative,
  findInstance, listInstances, createInstance, saveInstance,
  loadLauncherSettings, saveLauncherSettings
} from '../common/Store';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens,
  ProgressInfo, formatBytes
} from '../common/Theme';

@Entry
@Component
struct Import {
  @StorageProp('hslSystemColorMode') @Watch('onColorModeChange') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');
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

  onColorModeChange(): void {
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(s.uiRadius);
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
      this.displayName = fu.name.toLowerCase().indexOf('diet') >= 0
        ? 'Slay the Spire 2 (Diet)'
        : 'Slay the Spire 2';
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
      // Stage the picker URI into the sandbox first: the temporary read grant is
      // attached to the URI (Desktop/Documents), and zlib needs a plain path.
      const stagedZip: string = tmp + '/in.zip';
      let input: fs.File | undefined = undefined;
      let output: fs.File | undefined = undefined;
      try {
        input = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
        output = fs.openSync(stagedZip,
          fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
        fs.copyFileSync(input.fd, output.fd);
      } finally {
        if (input !== undefined) {
          try { fs.closeSync(input.fd); } catch (e) { }
        }
        if (output !== undefined) {
          try { fs.closeSync(output.fd); } catch (e) { }
        }
      }
      await zlib.decompressFile(stagedZip, tmp);
      try { fs.unlinkSync(stagedZip); } catch (e) { }
      this.pickedPath = tmp;
      this.busy = false;
      this.scan();
    } catch (e) {
      this.busy = false;
      hilog.error(0x3301, 'HSLImport', 'zip pick failed: %{public}s', JSON.stringify(e));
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
        this.pckSize = 0;
        if (this.found) {
          try {
            this.pckSize = fs.statSync(pck).size;
          } catch (e) {
            // ArkTS stat cannot see >= 1 GiB files in the public Download mount.
            const nSize: number = fileSizeNative(pck);
            this.pckSize = nSize > 0 ? nSize : 0;
          }
        }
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
        Text('导入游戏包').fontSize(18).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
        Button('返回', { type: ButtonType.Normal })
          .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12).height(34)
          .borderRadius(this.radius.btn).padding({ left: 16, right: 16 })
          .onClick(() => router.back())
      }
      .width('100%')
      .height(58)
      .padding({ left: 20, right: 20 })
      .backgroundColor(this.theme.bgDock)
      .border({ width: { bottom: 1 }, color: this.theme.border })

      Scroll() {
        Column({ space: 14 }) {
          Column({ space: 12 }) {
            Text('选择来源').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
            Row({ space: 10 }) {
              Button('选择 .pck 文件', { type: ButtonType.Normal })
                .backgroundColor(this.theme.accent).fontColor(this.theme.accentText).fontWeight(FontWeight.Medium)
                .height(38).borderRadius(this.radius.btn).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickPck(); })
              Button('选择 .zip 压缩包', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
                .height(38).borderRadius(this.radius.btn).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickZip(); })
              Button('选择文件夹', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
                .height(38).borderRadius(this.radius.btn).layoutWeight(1)
                .enabled(!this.busy)
                .onClick(() => { this.pickFolder(); })
            }.width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.pickedPath, placeholder: '或直接输入目录路径' })
                .layoutWeight(1).height(38).backgroundColor(this.theme.bgInput).fontColor(this.theme.fg)
                .placeholderColor(this.theme.dim).fontSize(12).borderRadius(this.radius.input)
                .onChange((v: string) => { this.pickedPath = v; })
              Button('扫描', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12)
                .height(38).borderRadius(this.radius.btn).padding({ left: 16, right: 16 })
                .onClick(() => this.scan())
            }.width('100%')
          }
          .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border }).alignItems(HorizontalAlign.Start)

          Column({ space: 12 }) {
            Row() {
              Text('确认导入').fontSize(15).fontColor(this.theme.fg).fontWeight(FontWeight.Medium).layoutWeight(1)
              if (this.found && this.pckSize > 0) {
                Text('已就绪 · ' + formatBytes(this.pckSize))
                  .fontSize(11).fontColor(this.theme.ok).backgroundColor(this.theme.okSoft)
                  .padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(this.radius.chip)
              }
            }.width('100%')

            TextInput({ text: this.displayName, placeholder: '版本名称' })
              .height(38).backgroundColor(this.theme.bgInput).fontColor(this.theme.fg).fontSize(13)
              .placeholderColor(this.theme.dim).borderRadius(this.radius.input)
              .onChange((v: string) => { this.displayName = v; })

            if (this.busy) {
              Column({ space: 6 }) {
                Row() {
                  Text(this.progressPhase).fontSize(12).fontColor(this.theme.accent).fontWeight(FontWeight.Medium)
                  Blank()
                  Text(this.progressPercent >= 0 ? (this.progressPercent.toString() + '%') : '处理中…')
                    .fontSize(12).fontColor(this.theme.fgSub)
                }.width('100%')
                Progress({
                  value: this.progressPercent >= 0 ? this.progressPercent : 35,
                  total: 100,
                  type: ProgressType.Linear
                })
                  .width('100%').height(5).color(this.theme.accent).backgroundColor(this.theme.bgTrack)
                  .style({ strokeWidth: 5, enableSmoothEffect: true })
                Text(this.progressDetail).fontSize(11).fontColor(this.theme.dim)
              }
              .width('100%').padding(12).borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
            } else {
              Text(this.status)
                .fontSize(12)
                .fontColor(this.found ? this.theme.ok : this.theme.fgSub)
                .padding(12)
                .width('100%')
                .borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgCardAlt)
            }

            Button(this.busy ? '导入中…' : '开始导入', { type: ButtonType.Normal })
              .backgroundColor(this.found && !this.busy ? this.theme.accent : this.theme.bgTrack)
              .fontColor(this.found && !this.busy ? this.theme.accentText : this.theme.dim)
              .fontWeight(FontWeight.Medium)
              .borderRadius(this.radius.btn)
              .width('100%').height(42)
              .enabled(this.found && !this.busy)
              .onClick(() => { this.doImport(); })
          }
          .width('100%').padding(16).borderRadius(this.radius.card).backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.found ? this.theme.borderHi : this.theme.border })
          .alignItems(HorizontalAlign.Start)
        }
        .padding(18)
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)
  }
}
