import { common } from '@kit.AbilityKit';
import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { activeRuntimeId, findRuntimePack, RuntimePack } from '../common/Runtime';
import {
  InstanceMeta, VersionMeta, storeInit, listInstances, listVersions,
  findVersion, prepareLaunch, touchInstance, createInstance
} from '../common/Store';

const DOMAIN: number = 0x3300;
const TAG: string = 'HSLLauncher';

const BG: string = '#0E0F13';
const CARD: string = '#171922';
const CARD_HI: string = '#1D202B';
const FG: string = '#E8E9EE';
const DIM: string = '#8A8F9E';
const ACCENT: string = '#C9A227';

@Entry
@Component
struct Launcher {
  @State instances: InstanceMeta[] = [];
  @State versions: VersionMeta[] = [];
  @State busy: string = '';
  @State runtime: string = '';
  private ready: boolean = false;

  aboutToAppear(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    storeInit(ctx.filesDir);
    this.ready = true;
    this.refresh();
  }

  onPageShow(): void {
    if (this.ready) {
      this.refresh();
    }
  }

  private refresh(): void {
    this.instances = listInstances();
    this.versions = listVersions();
    const rid: string = activeRuntimeId();
    const rp: RuntimePack | undefined = rid.length > 0 ? findRuntimePack(rid) : undefined;
    this.runtime = rp === undefined ? '' : (rp.id + ' v' + rp.version);
  }

  private versionName(id: string): string {
    const v: VersionMeta | undefined = findVersion(id);
    return v === undefined ? '版本缺失' : v.name;
  }

  private async launch(item: InstanceMeta): Promise<void> {
    if (this.busy.length > 0) {
      return;
    }
    this.busy = '准备启动…';
    const res = await prepareLaunch(item);
    if (!res.ok) {
      this.busy = '';
      this.getUIContext().getPromptAction().showToast({ message: res.message });
      return;
    }
    touchInstance(item.id);
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      await ctx.startAbility({
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: 'GameAbility',
        parameters: { instanceId: item.id }
      });
      this.busy = '';
    } catch (e) {
      this.busy = '';
      hilog.error(DOMAIN, TAG, 'startAbility failed: %{public}s', JSON.stringify(e));
      this.getUIContext().getPromptAction().showToast({ message: '启动失败: ' + JSON.stringify(e) });
    }
  }

  private importOrNew(): void {
    router.pushUrl({ url: 'pages/Import' });
  }

  private newInstance(): void {
    if (this.versions.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: '请先导入游戏版本' });
      return;
    }
    const inst: InstanceMeta = createInstance('实例 ' + (this.instances.length + 1), this.versions[0].id);
    router.pushUrl({ url: 'pages/InstanceEdit', params: { instanceId: inst.id } });
  }

  @Builder
  emptyState() {
    Column() {
      Text('还没有游戏版本').fontSize(20).fontColor(FG).margin({ bottom: 8 })
      Text('导入本机的 Slay the Spire 2 目录或 zip 包，\n启动器只保存实例与配置，游戏本体留在你的数据区。')
        .fontSize(14).fontColor(DIM).textAlign(TextAlign.Center).margin({ bottom: 22 })
      Button('导入游戏', { type: ButtonType.Capsule })
        .backgroundColor(ACCENT).fontColor('#111').width(200).height(46)
        .onClick(() => this.importOrNew())
    }
    .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
  }

  @Builder
  instanceCard(item: InstanceMeta) {
    Column() {
      Row() {
        Column() {
          Text(item.name).fontSize(19).fontColor(FG)
          Text(this.versionName(item.versionId) + '  ·  ' + item.mods.length + ' 个 Mod')
            .fontSize(13).fontColor(DIM).margin({ top: 4 })
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)

        Button('启动', { type: ButtonType.Capsule })
          .backgroundColor(ACCENT).fontColor('#111').width(96).height(40)
          .onClick(() => { this.launch(item); })
        Button('编辑', { type: ButtonType.Capsule })
          .backgroundColor('#2A2E3A').fontColor(FG).width(80).height(40)
          .margin({ left: 8 })
          .onClick(() => {
            router.pushUrl({ url: 'pages/InstanceEdit', params: { instanceId: item.id } });
          })
      }
      .width('100%')
    }
    .padding(18).borderRadius(14).backgroundColor(CARD)
    .width('100%').margin({ bottom: 12 })
  }

  build() {
    Column() {
      Row() {
        Column() {
          Text('HSL').fontSize(26).fontColor(FG).fontWeight(FontWeight.Bold)
          Text('HarmonyOS 启动器  ·  Slay the Spire 2').fontSize(13).fontColor(DIM).margin({ top: 4 })
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)

        Button('运行时', { type: ButtonType.Capsule })
          .backgroundColor('#2A2E3A').fontColor(FG).width(84).height(38)
          .onClick(() => { router.pushUrl({ url: 'pages/Runtime' }); })
        Button('日志', { type: ButtonType.Capsule })
          .backgroundColor('#2A2E3A').fontColor(FG).width(76).height(38)
          .onClick(() => { router.pushUrl({ url: 'pages/Logs' }); })
        Button('导入游戏', { type: ButtonType.Capsule })
          .backgroundColor(ACCENT).fontColor('#111').width(112).height(38).margin({ left: 10 })
          .onClick(() => this.importOrNew())
      }
      .width('100%').padding({ left: 22, right: 22, top: 18, bottom: 14 })

      Scroll() {
        Column() {
          if (this.instances.length === 0) {
            this.emptyState()
          } else {
            ForEach(this.instances, (item: InstanceMeta) => {
              this.instanceCard(item)
            }, (item: InstanceMeta) => item.id)
            if (this.versions.length === 0) {
              Text('实例引用的版本已丢失，请重新导入。').fontSize(13).fontColor('#E57373').margin(12)
            }
          }
        }
        .padding({ left: 22, right: 22, top: 8, bottom: 24 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)

      Row() {
        Text(this.busy.length > 0 ? this.busy : ('版本 ' + this.versions.length + '   ·   实例 ' + this.instances.length +
          (this.runtime.length > 0 ? ('   ·   运行时 ' + this.runtime) : '   ·   运行时缺失')))
          .fontSize(12).fontColor(DIM).layoutWeight(1)
        if (this.versions.length > 0) {
          Button('新建实例', { type: ButtonType.Capsule })
            .backgroundColor('#2A2E3A').fontColor(FG).height(34)
            .onClick(() => this.newInstance())
        }
      }
      .width('100%').padding({ left: 22, right: 22, top: 8, bottom: 12 })
    }
    .width('100%').height('100%').backgroundColor(BG)
  }
}
