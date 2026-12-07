import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { picker, fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { zlib, deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { router } from '@kit.ArkUI';
import {
  importGameFolder, importPckFile, ImportResult, storeInit, sandboxRoot,
  mkdirp, removeTree, locateGameRoot, findGamePckInDir, fileSizeNative,
  findInstance, listInstances, createInstance, saveInstance,
  loadLauncherSettings, saveLauncherSettings, LauncherSettings,
  ensureDownloadPermission
} from '../common/Store';
import { isZipRuntimeReady } from '../common/Runtimes';
import { DownloadCancelToken } from '../common/Runtime';
import {
  StepStatus, OneClickProgress, OneClickResult, runOneClickInstall,
  DEFAULT_RUNTIME_CORECLR_ASSET, DEFAULT_DIET_ASSET
} from '../common/OneClickInstall';
import {
  ThemePalette, RadiusTokens, resolveThemePalette, getRadiusTokens,
  ProgressInfo, formatBytes
} from '../common/Theme';
import { QuarkBackupButton, QuarkBackupModal } from '../common/QuarkBackup';

interface SourcePreset {
  id: string;
  label: string;
}

const SOURCE_PRESETS: SourcePreset[] = [
  { id: 'auto', label: '自动' },
  { id: 'cdn', label: 'CDN' },
  { id: 'github', label: 'GitHub' },
  { id: 'custom', label: '自定义镜像' }
];

@Entry
@Component
struct Import {
  @StorageProp('hslSystemColorMode') @Watch('onColorModeChange') systemColorMode: number =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @State theme: ThemePalette = resolveThemePalette('crimson', ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
  @State radius: RadiusTokens = getRadiusTokens('sharp');

  // Local import state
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

  // 3.0 One-click install state
  @State ocSourceMode: string = 'auto';
  @State ocMirrorUrl: string = '';
  @State ocInstallRuntime: boolean = true;
  @State ocInstallDiet: boolean = true;
  @State ocRunning: boolean = false;
  @State ocRuntimeStatus: StepStatus = 'idle';
  @State ocDietStatus: StepStatus = 'idle';
  @State ocRuntimeNote: string = DEFAULT_RUNTIME_CORECLR_ASSET;
  @State ocDietNote: string = DEFAULT_DIET_ASSET;
  @State ocPhase: string = '';
  @State ocDetail: string = '';
  @State ocPercent: number = -1;
  @State ocMessage: string = '';
  @State ocReady: boolean = false;
  @State zipRuntimeInstalled: boolean = false;
  @State showQuarkBackup: boolean = false;
  @State winW: number = 0;
  @State winH: number = 0;

  private cancelToken: DownloadCancelToken | undefined = undefined;

  private isShortViewport(): boolean {
    if (this.winH > 0) {
      return this.winH < 520;
    }
    return deviceInfo.deviceType === 'phone';
  }

  private isNarrowWidth(): boolean {
    return this.winW > 0 && this.winW < 600;
  }

  onColorModeChange(): void {
    const s = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
  }

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir, ctx.resourceManager);
    const s: LauncherSettings = loadLauncherSettings();
    this.theme = resolveThemePalette(s.uiTheme, this.systemColorMode);
    this.radius = getRadiusTokens(s.uiRadius);
    this.ocSourceMode = s.installSource.length > 0 ? s.installSource : 'auto';
    this.ocMirrorUrl = s.customMirrorUrl ?? '';
    this.refreshRuntimeReady();
  }

  aboutToDisappear(): void {
    this.cleanupTmp();
  }

  private refreshRuntimeReady(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.zipRuntimeInstalled = isZipRuntimeReady(ctx, 'coreclr');
    if (this.zipRuntimeInstalled && !this.ocRunning) {
      this.ocRuntimeNote = '已安装 (内置)';
    }
  }

  private saveSourcePrefs(): void {
    const s: LauncherSettings = loadLauncherSettings();
    s.installSource = this.ocSourceMode;
    s.customMirrorUrl = this.ocMirrorUrl.trim();
    saveLauncherSettings(s);
  }

  private stepColor(st: StepStatus): string {
    if (st === 'done') {
      return this.theme.ok;
    }
    if (st === 'error') {
      return this.theme.err;
    }
    if (st === 'running') {
      return this.theme.accent;
    }
    return this.theme.dim;
  }

  private stepLabel(st: StepStatus): string {
    if (st === 'done') {
      return '完成';
    }
    if (st === 'error') {
      return '失败';
    }
    if (st === 'running') {
      return '进行中';
    }
    if (st === 'skipped') {
      return '跳过';
    }
    return '待安装';
  }

  private async startOneClick(): Promise<void> {
    if (this.ocRunning || this.busy) {
      return;
    }
    if (!this.ocInstallRuntime && !this.ocInstallDiet) {
      this.ocMessage = '请至少选择一项安装内容';
      return;
    }
    if (this.ocSourceMode === 'custom' && this.ocMirrorUrl.trim().length === 0) {
      this.ocMessage = '请输入自定义镜像或 Release URL';
      return;
    }
    this.saveSourcePrefs();
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      this.ocMessage = '未授予下载目录读写权限，请先允许访问「下载目录」后再安装';
      this.getUIContext().getPromptAction().showToast({ message: this.ocMessage });
      return;
    }
    const s: LauncherSettings = loadLauncherSettings();
    const token: DownloadCancelToken = { cancelled: false };
    this.cancelToken = token;
    this.ocRunning = true;
    this.ocReady = false;
    this.ocMessage = '';
    this.ocPhase = '准备安装';
    this.ocDetail = '正在连接下载源…';
    this.ocPercent = -1;

    const res: OneClickResult = await runOneClickInstall(
      {
        ctx: ctx,
        installRuntime: this.ocInstallRuntime,
        installDiet: this.ocInstallDiet,
        sourceMode: this.ocSourceMode,
        customMirrorUrl: this.ocMirrorUrl,
        customRuntimeUrl: s.customRuntimeUrl,
        customDietUrl: s.customDietUrl
      },
      (st: OneClickProgress) => {
        this.ocRuntimeStatus = st.runtimeStatus;
        this.ocDietStatus = st.dietStatus;
        this.ocRuntimeNote = st.runtimeNote;
        this.ocDietNote = st.dietNote;
        this.ocPhase = st.progress.phase;
        this.ocDetail = st.progress.detail;
        this.ocPercent = st.progress.percent;
      },
      token
    );

    this.ocRunning = false;
    this.cancelToken = undefined;

    if (!res.ok) {
      this.ocMessage = res.message;
      this.getUIContext().getPromptAction().showToast({ message: res.message });
      return;
    }

    if (res.versionId.length > 0) {
      this.bindVersion(res.versionId);
    }
    if (res.runtimeInstalled) {
      const updated: LauncherSettings = loadLauncherSettings();
      updated.runtimeChannel = 'coreclr';
      saveLauncherSettings(updated);
    }
    this.refreshRuntimeReady();
    this.ocReady = true;
    this.ocPercent = 100;
    this.ocMessage = '100% 就绪！可返回启动页直接点击「启动游戏」';
    AppStorage.setOrCreate<number>('hslStorageTick', Date.now());
    this.getUIContext().getPromptAction().showToast({ message: '一键安装完成，已就绪' });
  }

  private cancelOneClick(): void {
    if (this.cancelToken !== undefined && this.cancelToken.abort !== undefined) {
      this.cancelToken.abort();
    }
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
    this.status = info.phase + ' ' + info.detail;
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
    if (this.busy || this.ocRunning) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const permOk: boolean = await ensureDownloadPermission(ctx);
    if (!permOk) {
      this.status = '未授予下载目录读写权限，请先授予权限';
      this.getUIContext().getPromptAction().showToast({ message: this.status });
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

  @Builder
  stepRuntimeCard() {
    Row({ space: 8 }) {
      Circle({ width: 8, height: 8 }).fill(this.stepColor(this.ocRuntimeStatus))
      Column({ space: 2 }) {
        Row({ space: 6 }) {
          Text('CoreCLR 运行时').fontSize(12).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
          if (this.zipRuntimeInstalled && this.ocRuntimeStatus === 'idle') {
            Text('已安装')
              .fontSize(10).fontColor(this.theme.ok).backgroundColor(this.theme.okSoft)
              .padding({ left: 6, right: 6, top: 1, bottom: 1 }).borderRadius(this.radius.chip)
          } else {
            Text(this.stepLabel(this.ocRuntimeStatus))
              .fontSize(10).fontColor(this.stepColor(this.ocRuntimeStatus))
          }
        }
        Text(this.ocRuntimeNote).fontSize(10).fontColor(this.theme.dim)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.ocInstallRuntime })
        .selectedColor(this.theme.accent)
        .enabled(!this.ocRunning)
        .onChange((on: boolean) => { this.ocInstallRuntime = on; })
    }
    .width('100%')
    .padding(this.isShortViewport() ? 8 : 10)
    .borderRadius(this.radius.item)
    .backgroundColor(this.theme.bgCardAlt)
  }

  @Builder
  stepDietCard() {
    Row({ space: 8 }) {
      Circle({ width: 8, height: 8 }).fill(this.stepColor(this.ocDietStatus))
      Column({ space: 2 }) {
        Row({ space: 6 }) {
          Text('Diet 游戏包').fontSize(12).fontColor(this.theme.fg).fontWeight(FontWeight.Medium)
          Text(this.stepLabel(this.ocDietStatus))
            .fontSize(10).fontColor(this.stepColor(this.ocDietStatus))
        }
        Text(this.ocDietNote).fontSize(10).fontColor(this.theme.dim)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: this.ocInstallDiet })
        .selectedColor(this.theme.accent)
        .enabled(!this.ocRunning)
        .onChange((on: boolean) => { this.ocInstallDiet = on; })
    }
    .width('100%')
    .padding(this.isShortViewport() ? 8 : 10)
    .borderRadius(this.radius.item)
    .backgroundColor(this.theme.bgCardAlt)
  }

  @Builder
  oneClickCard() {
    Column({ space: this.isShortViewport() ? 8 : 12 }) {
      Row() {
        Column({ space: 2 }) {
          Row({ space: 8 }) {
            Text('一键安装（HSL 3.0）')
              .fontSize(this.isShortViewport() ? 14 : 15)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Medium)
            Text('CoreCLR ZIP + Diet')
              .fontSize(10)
              .fontColor(this.theme.onAccentSoft)
              .backgroundColor(this.theme.accentSoft)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(this.radius.chip)
          }
          Text('下载并部署 CoreCLR 运行时与 Diet 包')
            .fontSize(11).fontColor(this.theme.dim)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }.width('100%')

      // Source presets
      Row({ space: 4 }) {
        ForEach(SOURCE_PRESETS, (opt: SourcePreset) => {
          Button(opt.label, { type: ButtonType.Normal })
            .height(this.isShortViewport() ? 28 : 32)
            .borderRadius(this.radius.btn)
            .fontSize(this.isShortViewport() ? 11 : 12)
            .layoutWeight(1)
            .backgroundColor(this.ocSourceMode === opt.id ? this.theme.accentSoft : Color.Transparent)
            .fontColor(this.ocSourceMode === opt.id ? this.theme.onAccentSoft : this.theme.fgSub)
            .enabled(!this.ocRunning)
            .onClick(() => {
              this.ocSourceMode = opt.id;
              this.saveSourcePrefs();
            })
        }, (opt: SourcePreset) => opt.id)
      }
      .width('100%')
      .padding(3)
      .borderRadius(this.radius.item)
      .backgroundColor(this.theme.bgInput)

      // Custom mirror / release server URL input (always visible & accessible)
      Column({ space: 4 }) {
        Row() {
          Text('下载源 / 自定义镜像 URL')
            .fontSize(11).fontColor(this.theme.fgSub).fontWeight(FontWeight.Medium).layoutWeight(1)
          if (this.ocMirrorUrl.length > 0 && !this.ocRunning) {
            Text('清空')
              .fontSize(11).fontColor(this.theme.accent)
              .onClick(() => {
                this.ocMirrorUrl = '';
                this.saveSourcePrefs();
              })
          }
        }.width('100%')

        TextInput({
          text: this.ocMirrorUrl,
          placeholder: '如 http://192.168.31.10:8765/ 或 GitHub Release JSON 地址'
        })
          .height(this.isShortViewport() ? 32 : 36)
          .padding({ left: 10, right: 10, top: 0, bottom: 0 })
          .fontSize(12)
          .fontColor(this.theme.fg)
          .placeholderColor(this.theme.dim)
          .backgroundColor(this.theme.bgInput)
          .borderRadius(this.radius.input)
          .enabled(!this.ocRunning)
          .onChange((v: string) => {
            this.ocMirrorUrl = v;
            if (v.trim().length > 0 && this.ocSourceMode !== 'custom') {
              this.ocSourceMode = 'custom';
            }
            this.saveSourcePrefs();
          })
      }.width('100%').alignItems(HorizontalAlign.Start)

      // Step toggles
      if (this.isNarrowWidth()) {
        Column({ space: 6 }) {
          this.stepRuntimeCard()
          this.stepDietCard()
        }.width('100%')
      } else {
        Row({ space: 10 }) {
          Column() { this.stepRuntimeCard() }.layoutWeight(1)
          Column() { this.stepDietCard() }.layoutWeight(1)
        }.width('100%')
      }

      if (this.ocRunning) {
        Column({ space: 6 }) {
          Row() {
            Text(this.ocPhase).fontSize(12).fontColor(this.theme.accent).fontWeight(FontWeight.Medium)
            Blank()
            Text(this.ocPercent >= 0 ? (this.ocPercent.toString() + '%') : '处理中…')
              .fontSize(12).fontColor(this.theme.fgSub)
          }.width('100%')
          Progress({
            value: this.ocPercent >= 0 ? this.ocPercent : 35,
            total: 100,
            type: ProgressType.Linear
          })
            .width('100%').height(5).color(this.theme.accent).backgroundColor(this.theme.bgTrack)
            .style({ strokeWidth: 5, enableSmoothEffect: true })
          Text(this.ocDetail).fontSize(11).fontColor(this.theme.dim)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%').padding(this.isShortViewport() ? 9 : 12)
        .borderRadius(this.radius.item).backgroundColor(this.theme.bgCardAlt)
      } else if (this.ocMessage.length > 0) {
        Text(this.ocMessage)
          .fontSize(12)
          .fontColor(this.ocReady ? this.theme.ok : this.theme.err)
          .padding(10)
          .width('100%')
          .borderRadius(this.radius.item)
          .backgroundColor(this.ocReady ? this.theme.okSoft : this.theme.errSoft)
      }

      Row({ space: 10 }) {
        if (this.ocRunning) {
          Button('取消下载', { type: ButtonType.Normal })
            .backgroundColor(this.theme.errSoft).fontColor(this.theme.err)
            .fontWeight(FontWeight.Medium).borderRadius(this.radius.btn)
            .layoutWeight(1).height(this.isShortViewport() ? 34 : 40)
            .onClick(() => { this.cancelOneClick(); })
        } else {
          Button('一键安装', { type: ButtonType.Normal })
            .backgroundColor((this.ocInstallRuntime || this.ocInstallDiet) && !this.busy
              ? this.theme.accent : this.theme.bgTrack)
            .fontColor((this.ocInstallRuntime || this.ocInstallDiet) && !this.busy
              ? this.theme.accentText : this.theme.dim)
            .fontWeight(FontWeight.Medium)
            .borderRadius(this.radius.btn)
            .layoutWeight(1).height(this.isShortViewport() ? 34 : 40)
            .enabled((this.ocInstallRuntime || this.ocInstallDiet) && !this.busy)
            .onClick(() => { this.startOneClick(); })

          if (this.ocReady) {
            Button('返回启动游戏', { type: ButtonType.Normal })
              .backgroundColor(this.theme.okSoft).fontColor(this.theme.ok)
              .fontWeight(FontWeight.Medium).borderRadius(this.radius.btn)
              .height(this.isShortViewport() ? 34 : 40).padding({ left: 18, right: 18 })
              .onClick(() => { router.back(); })
          }
        }
      }.width('100%')
    }
    .width('100%')
    .padding(this.isShortViewport() ? 11 : 16)
    .borderRadius(this.radius.card)
    .backgroundColor(this.theme.bgCard)
    .border({ width: 1, color: this.ocReady ? this.theme.ok : this.theme.border })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Stack() {
      Column() {
        Row() {
          Text('导入与安装')
            .fontSize(this.isShortViewport() ? 16 : 18)
            .fontColor(this.theme.fg)
            .fontWeight(FontWeight.Medium)
            .layoutWeight(1)
          Row({ space: 8 }) {
            QuarkBackupButton({
              theme: this.theme,
              radius: this.radius,
              btnHeight: this.isShortViewport() ? 28 : 34,
              onOpen: () => { this.showQuarkBackup = true; }
            })
            Button('返回', { type: ButtonType.Normal })
              .backgroundColor(this.theme.btnSec)
              .fontColor(this.theme.fg)
              .fontSize(this.isShortViewport() ? 11 : 12)
              .height(this.isShortViewport() ? 28 : 34)
              .borderRadius(this.radius.btn)
              .padding({ left: this.isShortViewport() ? 12 : 16, right: this.isShortViewport() ? 12 : 16 })
              .onClick(() => router.back())
          }
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .height(this.isShortViewport() ? 42 : 58)
        .padding({ left: this.isShortViewport() ? 12 : 20, right: this.isShortViewport() ? 12 : 20 })
        .backgroundColor(this.theme.bgDock)
        .border({ width: { bottom: 1 }, color: this.theme.border })
        .alignItems(VerticalAlign.Center)

      Scroll() {
        Column({ space: this.isShortViewport() ? 10 : 14 }) {
          this.oneClickCard()

          Column({ space: this.isShortViewport() ? 9 : 12 }) {
            Text('手动导入本地游戏包')
              .fontSize(this.isShortViewport() ? 14 : 15)
              .fontColor(this.theme.fg)
              .fontWeight(FontWeight.Medium)
            Row({ space: this.isShortViewport() ? 6 : 10 }) {
              Button('选择 .pck 文件', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
                .fontWeight(FontWeight.Medium)
                .fontSize(this.isShortViewport() ? 11 : 12)
                .height(this.isShortViewport() ? 32 : 38)
                .borderRadius(this.radius.btn).layoutWeight(1)
                .enabled(!this.busy && !this.ocRunning)
                .onClick(() => { this.pickPck(); })
              Button('选择 .zip 压缩包', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
                .fontSize(this.isShortViewport() ? 11 : 12)
                .height(this.isShortViewport() ? 32 : 38)
                .borderRadius(this.radius.btn).layoutWeight(1)
                .enabled(!this.busy && !this.ocRunning)
                .onClick(() => { this.pickZip(); })
              Button('选择文件夹', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg)
                .fontSize(this.isShortViewport() ? 11 : 12)
                .height(this.isShortViewport() ? 32 : 38)
                .borderRadius(this.radius.btn).layoutWeight(1)
                .enabled(!this.busy && !this.ocRunning)
                .onClick(() => { this.pickFolder(); })
            }.width('100%')

            Row({ space: 8 }) {
              TextInput({ text: this.pickedPath, placeholder: '或直接输入目录路径' })
                .layoutWeight(1)
                .height(this.isShortViewport() ? 32 : 38)
                .backgroundColor(this.theme.bgInput)
                .fontColor(this.theme.fg)
                .placeholderColor(this.theme.dim)
                .fontSize(12)
                .borderRadius(this.radius.input)
                .onChange((v: string) => { this.pickedPath = v; })
              Button('扫描', { type: ButtonType.Normal })
                .backgroundColor(this.theme.btnSec).fontColor(this.theme.fg).fontSize(12)
                .height(this.isShortViewport() ? 32 : 38).borderRadius(this.radius.btn)
                .padding({ left: 16, right: 16 })
                .onClick(() => this.scan())
            }.width('100%')
          }
          .width('100%')
          .padding(this.isShortViewport() ? 11 : 16)
          .borderRadius(this.radius.card)
          .backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.theme.border })
          .alignItems(HorizontalAlign.Start)

          Column({ space: this.isShortViewport() ? 9 : 12 }) {
            Row() {
              Text('确认本地导入')
                .fontSize(this.isShortViewport() ? 14 : 15)
                .fontColor(this.theme.fg)
                .fontWeight(FontWeight.Medium)
                .layoutWeight(1)
              if (this.found && this.pckSize > 0) {
                Row({ space: 6 }) {
                  Text('已就绪')
                    .fontSize(11).fontColor(this.theme.ok).backgroundColor(this.theme.okSoft)
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(this.radius.chip)
                  Text(formatBytes(this.pckSize))
                    .fontSize(11).fontFamily('monospace').fontColor(this.theme.fgSub)
                }
              }
            }.width('100%')

            TextInput({ text: this.displayName, placeholder: '版本名称' })
              .height(this.isShortViewport() ? 32 : 38)
              .backgroundColor(this.theme.bgInput)
              .fontColor(this.theme.fg)
              .fontSize(13)
              .placeholderColor(this.theme.dim)
              .borderRadius(this.radius.input)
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
                .padding(this.isShortViewport() ? 9 : 12)
                .width('100%')
                .borderRadius(this.radius.item)
                .backgroundColor(this.theme.bgCardAlt)
            }

            Button(this.busy ? '导入中…' : '开始导入', { type: ButtonType.Normal })
              .backgroundColor(this.found && !this.busy ? this.theme.accent : this.theme.bgTrack)
              .fontColor(this.found && !this.busy ? this.theme.accentText : this.theme.dim)
              .fontWeight(FontWeight.Medium)
              .borderRadius(this.radius.btn)
              .width('100%').height(this.isShortViewport() ? 36 : 42)
              .enabled(this.found && !this.busy && !this.ocRunning)
              .onClick(() => { this.doImport(); })
          }
          .width('100%')
          .padding(this.isShortViewport() ? 11 : 16)
          .borderRadius(this.radius.card)
          .backgroundColor(this.theme.bgCard)
          .border({ width: 1, color: this.found ? this.theme.borderHi : this.theme.border })
          .alignItems(HorizontalAlign.Start)
        }
        .padding(this.isShortViewport() ? 10 : 18)
        .width('100%')
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)

      if (this.showQuarkBackup) {
        QuarkBackupModal({
          theme: this.theme,
          radius: this.radius,
          onClose: () => { this.showQuarkBackup = false; }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.theme.bgRoot)
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      const w: number = Number(newVal.width);
      const h: number = Number(newVal.height);
      if (w > 0 && w !== this.winW) {
        this.winW = w;
      }
      if (h > 0 && h !== this.winH) {
        this.winH = h;
      }
    })
  }
}
