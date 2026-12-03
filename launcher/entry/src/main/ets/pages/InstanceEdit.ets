import { common } from '@kit.AbilityKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { router } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  InstanceMeta, VersionMeta, storeInit, findInstance, listVersions, saveInstance,
  deleteInstance, listModFiles, importMod, instanceDir, mkdirp
} from '../common/Store';

const BG: string = '#0E0F13';
const CARD: string = '#171922';
const FG: string = '#E8E9EE';
const DIM: string = '#8A8F9E';
const ACCENT: string = '#C9A227';

interface EditParams {
  instanceId: string;
}

@Entry
@Component
struct InstanceEdit {
  @State instance: InstanceMeta | undefined = undefined;
  @State versions: VersionMeta[] = [];
  @State modFiles: string[] = [];
  @State selectedVersion: number = 0;
  @State renderScale: number = 1.0;
  @State status: string = '';

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    const params = router.getParams() as EditParams;
    if (params === undefined || params.instanceId === undefined) {
      this.status = '缺少实例参数';
      return;
    }
    const found: InstanceMeta | undefined = findInstance(params.instanceId);
    if (found === undefined) {
      this.status = '实例不存在';
      return;
    }
    this.instance = found;
    this.versions = listVersions();
    this.renderScale = found.renderScale;
    for (let i = 0; i < this.versions.length; i++) {
      if (this.versions[i].id === found.versionId) {
        this.selectedVersion = i;
      }
    }
    this.modFiles = listModFiles(found.id);
  }

  private persist(): void {
    const inst: InstanceMeta | undefined = this.instance;
    if (inst === undefined) {
      return;
    }
    if (this.versions.length > 0 && this.selectedVersion < this.versions.length) {
      inst.versionId = this.versions[this.selectedVersion].id;
    }
    inst.renderScale = this.renderScale;
    saveInstance(inst);
    this.status = '已保存';
  }

  private async addMods(): Promise<void> {
    const inst: InstanceMeta | undefined = this.instance;
    if (inst === undefined) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const p = new picker.DocumentViewPicker(ctx);
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 10;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['.dll', '.pck'];
      const uris: string[] = await p.select(opt);
      mkdirp(instanceDir(inst.id) + '/mods');
      for (let i = 0; i < uris.length; i++) {
        const fu = new fileUri.FileUri(uris[i]);
        const name: string = fu.name;
        await fs.copyFile(uris[i], instanceDir(inst.id) + '/mods/' + name);
        if (!inst.mods.includes(name)) {
          inst.mods.push(name);
        }
      }
      saveInstance(inst);
      this.modFiles = listModFiles(inst.id);
      this.status = '已导入 ' + uris.length + ' 个 Mod 文件';
    } catch (e) {
      this.status = '导入 Mod 失败: ' + JSON.stringify(e);
    }
  }

  private toggleMod(name: string, on: boolean): void {
    const inst: InstanceMeta | undefined = this.instance;
    if (inst === undefined) {
      return;
    }
    const idx: number = inst.mods.indexOf(name);
    if (on && idx < 0) {
      inst.mods.push(name);
    } else if (!on && idx >= 0) {
      inst.mods.splice(idx, 1);
    }
    saveInstance(inst);
  }

  private removeInstance(): void {
    const inst: InstanceMeta | undefined = this.instance;
    if (inst === undefined) {
      return;
    }
    deleteInstance(inst.id);
    router.back();
  }

  build() {
    Column() {
      Row() {
        Text('实例设置').fontSize(24).fontColor(FG).fontWeight(FontWeight.Bold).layoutWeight(1)
        Button('返回').backgroundColor('#2A2E3A').fontColor(FG).height(36)
          .onClick(() => router.back())
      }
      .width('100%').padding({ left: 22, right: 22, top: 16, bottom: 10 })

      Scroll() {
        Column() {
          Text('名称').fontSize(12).fontColor(DIM).margin({ bottom: 6 })
          TextInput({ text: this.instance?.name ?? '' })
            .height(44).backgroundColor(CARD).fontColor(FG)
            .onChange((v: string) => {
              const inst: InstanceMeta | undefined = this.instance;
              if (inst !== undefined) {
                inst.name = v;
              }
            })

          Text('游戏版本').fontSize(12).fontColor(DIM).margin({ top: 18, bottom: 6 })
          if (this.versions.length > 0) {
            Select(this.versions.map((v: VersionMeta): SelectOption => {
              return { value: v.name + '  (' + (v.pckBytes / 1e9).toFixed(2) + ' GB)' };
            }))
              .selected(this.selectedVersion)
              .value(this.versions[this.selectedVersion].name)
              .backgroundColor(CARD).fontColor(FG).width('100%')
              .onSelect((index: number) => { this.selectedVersion = index; })
          } else {
            Text('无可用版本，请先导入游戏').fontSize(13).fontColor('#E57373')
          }

          Row() {
            Text('渲染缩放').fontSize(13).fontColor(FG).layoutWeight(1)
            Text(this.renderScale.toFixed(2) + 'x').fontSize(13).fontColor(ACCENT)
          }.width('100%').margin({ top: 20, bottom: 2 })
          Slider({ value: this.renderScale, min: 0.5, max: 1.5, step: 0.05 })
            .width('100%').selectedColor(ACCENT)
            .onChange((v: number) => { this.renderScale = v; })

          Text('联机主机（可选，LAN 直连 IP）').fontSize(12).fontColor(DIM).margin({ top: 14, bottom: 6 })
          TextInput({ text: this.instance?.mpHost ?? '', placeholder: '192.168.1.10' })
            .height(44).backgroundColor(CARD).fontColor(FG)
            .onChange((v: string) => {
              const inst: InstanceMeta | undefined = this.instance;
              if (inst !== undefined) {
                inst.mpHost = v;
              }
            })

          Row() {
            Text('Mod').fontSize(16).fontColor(FG).fontWeight(FontWeight.Medium).layoutWeight(1)
            Button('添加文件', { type: ButtonType.Capsule })
              .backgroundColor('#2A2E3A').fontColor(FG).height(36)
              .onClick(() => { this.addMods(); })
          }.width('100%').margin({ top: 22, bottom: 8 })

          if (this.modFiles.length === 0) {
            Text('尚未导入 Mod。添加 .dll / .pck 后会出现在这里；运行期加载在 HSL P3 生效。')
              .fontSize(12).fontColor(DIM)
          } else {
            ForEach(this.modFiles, (name: string) => {
              Row() {
                Column() {
                  Text(name).fontSize(14).fontColor(FG)
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.instance?.mods.includes(name) ?? false })
                  .selectedColor(ACCENT)
                  .onChange((on: boolean) => this.toggleMod(name, on))
              }
              .width('100%').padding({ top: 8, bottom: 8 })
            }, (name: string) => name)
          }

          Text(this.status).fontSize(12).fontColor(DIM).margin({ top: 16 })

          Row() {
            Button('保存', { type: ButtonType.Capsule })
              .backgroundColor(ACCENT).fontColor('#111').layoutWeight(1).height(46)
              .onClick(() => this.persist())
            Button('删除实例', { type: ButtonType.Capsule })
              .backgroundColor('#3A2326').fontColor('#FF8A80').height(46).margin({ left: 10 })
              .onClick(() => this.removeInstance())
          }.width('100%').margin({ top: 12 })
        }
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 22, right: 22, top: 8, bottom: 30 })
      }
      .layoutWeight(1).scrollBar(BarState.Off)
    }
    .width('100%').height('100%').backgroundColor(BG)
  }
}
