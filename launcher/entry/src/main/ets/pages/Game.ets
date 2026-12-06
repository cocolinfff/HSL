/**************************************************************************/
/*  Index.ets                                                             */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

import plugin, { SimplifiedKeyEvent, SimplifiedMouseEvent } from 'libentry.so';
import { resourceManager } from '@kit.LocalizationKit';
import { window } from '@kit.ArkUI';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { KeyCode } from '@kit.InputKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';

interface LaunchPathsDoc {
  pckPath?: string;
  modsDir?: string;
  saveDir?: string;
  logDir?: string;
  runtimeDir?: string;
}

const DOMAIN: number = 0x3301;
const TAG: string = 'HSLGame';

class PluginXComponentController extends XComponentController {
  ctx: common.UIAbilityContext
  resMgr: resourceManager.ResourceManager
  windowId: number

  constructor(context: common.UIAbilityContext, resourceManager: resourceManager.ResourceManager) {
    super()
    this.ctx = context
    this.resMgr = resourceManager
    this.windowId = this.ctx.windowStage.getMainWindowSync()
      .getWindowProperties()
      .id
  }

  onSurfaceCreated(surfaceId: string): void {
    plugin.setResourceManager(this.resMgr)
    plugin.setWindowId(this.windowId)
    plugin.setSurfaceId(BigInt(surfaceId))
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    plugin.changeSurface(BigInt(surfaceId), rect.surfaceWidth, rect.surfaceHeight)
  }

  onSurfaceDestroyed(surfaceId: string): void {
    plugin.destroySurface(BigInt(surfaceId))
  }
}

@Entry
@Component
struct Index {
  // Hsts1: ArkUI may report MouseButton.None on release; reuse the last
  // real button so NClickableControl sees a matching press/release pair.
  lastMouseButton: number = 1
  // Hsts1: dedupe the mouse half of a trackpad click (see
  // patch_host.py: patch_index_dedupe).
  lastTouchTime: number = 0
  lastTouchX: number = 0
  lastTouchY: number = 0
  context = this.getUIContext().getHostContext() as common.UIAbilityContext
  resMgr = this.context.resourceManager
  mainWindow: window.Window = this.context.windowStage.getMainWindowSync()
  controller: XComponentController = new PluginXComponentController(this.context, this.resMgr)
  @State permissionDenied: boolean = false
  @State setupError: string = ''
  private setupStarted: boolean = false
  private setupDone: boolean = false

  aboutToAppear() {
    this.mainWindow.on('windowSizeChange', (size: Size) => {
      this.setXComponentSurfaceRect(size)
    })
  }

  aboutToDisappear() {
    this.mainWindow.off('windowSizeChange')
  }

  convertMouseButton(button: MouseButton) {
    switch (button) {
      case MouseButton.Left:
        return 1;
      case MouseButton.Right:
        return 2;
      case MouseButton.Middle:
        return 3;
      case MouseButton.Forward:
        return 8;
      case MouseButton.Back:
        return 9;
    }
    return 0;
  }

  convertMouseAction(action: MouseAction) {
    switch (action) {
      case MouseAction.Press:
        return 0;
      case MouseAction.Release:
        return 1;
    }
    return 2;
  }

  setXComponentSurfaceRect(size: Size) {
    this.controller.setXComponentSurfaceRect({
      offsetX: 0,
      offsetY: 0,
      surfaceWidth: size.width,
      surfaceHeight: size.height
    });
  }

  needsDownloadPermission(): boolean {
    if (deviceInfo.deviceType === 'phone') {
      return false
    }
    if (!canIUse('SystemCapability.FileManagement.File.Environment.FolderObtain')) {
      return false
    }
    try {
      const launchPath: string = this.context.filesDir + '/launch.json'
      const raw: string = fs.readTextSync(launchPath)
      const doc = JSON.parse(raw) as LaunchPathsDoc
      const paths: Array<string> = [
        typeof doc.pckPath === 'string' ? doc.pckPath : '',
        typeof doc.modsDir === 'string' ? doc.modsDir : '',
        typeof doc.saveDir === 'string' ? doc.saveDir : '',
        typeof doc.logDir === 'string' ? doc.logDir : '',
        typeof doc.runtimeDir === 'string' ? doc.runtimeDir : ''
      ]
      for (let i = 0; i < paths.length; i++) {
        if (paths[i].startsWith('/storage/')) {
          return true
        }
      }
      return false
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'read launch.json failed: %{public}s', JSON.stringify(err))
      return true
    }
  }

  ensurePermissionAndSetup() {
    if (this.setupStarted) {
      return
    }
    this.setupStarted = true
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager()
    const tokenId: number = this.context.applicationInfo.accessTokenId
    const download: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY'
    const needDownload: boolean = this.needsDownloadPermission()
    const rawWanted: Array<Permissions> = []
    try {
      const raw = this.context.resourceManager.getStringSync($r('app.string.user_permissions'))
      raw.split(',').forEach((value: string) => {
        const trimmed = value.trim()
        if (trimmed.length > 0) {
          rawWanted.push(trimmed as Permissions)
        }
      })
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'read user_permissions failed: %{public}s', JSON.stringify(err))
    }
    const wanted: Array<Permissions> = []
    let hasDownload = false
    rawWanted.forEach((perm: Permissions) => {
      if (perm === download) {
        if (needDownload && !hasDownload) {
          wanted.push(perm)
          hasDownload = true
        }
      } else {
        wanted.push(perm)
      }
    })
    if (needDownload && !hasDownload) {
      wanted.push(download)
    }
    const missing: Array<Permissions> = []
    wanted.forEach((perm: Permissions) => {
      let granted = false
      try {
        granted = atManager.checkAccessTokenSync(tokenId, perm) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED
      } catch (err) {
        granted = false
      }
      if (!granted) {
        missing.push(perm)
      }
    })
    if (missing.length === 0) {
      this.finishSetup(wanted)
      return
    }
    atManager.requestPermissionsFromUser(this.context, missing).then((data) => {
      const allowed: Array<Permissions> = []
      for (let i = 0; i < data.authResults.length; i++) {
        if (data.authResults[i] === 0) {
          allowed.push(missing[i])
        }
      }
      let downloadOk = missing.indexOf(download) < 0
      allowed.forEach((perm: Permissions) => {
        if (perm === download) {
          downloadOk = true
        }
      })
      if (downloadOk) {
        this.permissionDenied = false
        this.finishSetup(wanted)
      } else {
        this.permissionDenied = true
      }
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'requestPermissionsFromUser failed: %{public}s', JSON.stringify(err))
      this.permissionDenied = true
    })
  }

  retryPermission() {
    const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager()
    const download: Permissions = 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY'
    atManager.requestPermissionOnSetting(this.context, [download]).then((result: Array<abilityAccessCtrl.GrantStatus>) => {
      const granted = result.length > 0 && result[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED
      if (granted) {
        this.setupStarted = false
        this.setupDone = false
        this.permissionDenied = false
        this.setupError = ''
        this.ensurePermissionAndSetup()
      } else {
        this.permissionDenied = true
      }
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'requestPermissionOnSetting failed: %{public}s', JSON.stringify(err))
    })
  }

  isWritableCodeMemoryError(msg: string): boolean {
    return msg.toLowerCase().indexOf('mprotect') >= 0 ||
      msg.indexOf('ALLOW_WRITABLE_CODE_MEMORY') >= 0
  }

  finishSetup(allowed: Array<Permissions>) {
    if (this.setupDone) {
      return
    }
    this.setupDone = true
    const names: Array<string> = []
    allowed.forEach((perm: Permissions) => names.push(perm as string))
    hilog.info(DOMAIN, TAG, 'plugin.setup allowed=%{public}s', names.join(','))
    // Defer one macrotask so the XComponent surface is attached before godot_init.
    setTimeout(() => {
      const errMsg: string = plugin.setup(names.join(',')) ?? ''
      if (typeof errMsg === 'string' && errMsg.length > 0) {
        hilog.error(DOMAIN, TAG, 'plugin.setup failed: %{public}s', errMsg)
        this.setupError = errMsg
      }
    }, 0)
  }

  build() {
    Stack() {
      XComponent({
        id: "window",
        type: XComponentType.SURFACE,
        controller: this.controller,
      })
        .onLoad(() => {
          const rect = this.mainWindow.getWindowProperties().windowRect
          this.setXComponentSurfaceRect(rect)
          this.ensurePermissionAndSetup()
        })
        .onTouch((event) => {
          let events: plugin.SimplifiedTouchEvent[] = [];
          let ctx = this.getUIContext()
          for (let index = 0; index < event.touches.length; index++) {
            const touch = event.touches[index];
            events.push({
              type: touch.type,
              id: touch.id,
              x: ctx.vp2px(touch.x),
              y: ctx.vp2px(touch.y),
            })
          }
          if (events.length > 0) {
            console.info(`HSTS touch raw=${event.touches[0].x},${event.touches[0].y} px=${events[0].x},${events[0].y}`)
            this.lastTouchTime = Date.now()
            this.lastTouchX = events[0].x
            this.lastTouchY = events[0].y
          }
          plugin.inputTouch(events);
        })
        .onMouse((event) => {
          let button = this.convertMouseButton(event.button)
          let type = this.convertMouseAction(event.action)
          // ArkUI can report None on release; reuse the last real button so
          // NClickableControl (potions, cards, ...) gets press AND release.
          if (button == 0 && type != 2) {
            button = this.lastMouseButton
          }
          if (button != 0) {
            this.lastMouseButton = button
          }
          if (button == 0 && type != 2) {
            return
          }
          let ctx = this.getUIContext()
          let mouseEvent: SimplifiedMouseEvent = {
            type: type,
            button: button,
            mask: 0,
            x: ctx.vp2px(event.x),
            y: ctx.vp2px(event.y),
          };
          if (event.pressedButtons) {
            for (let index = 0; index < event.pressedButtons.length; index++) {
              // Godot MouseButtonMask is 1 << (button - 1), not 1 << button.
              mouseEvent.mask |= 1 << (this.convertMouseButton(event.pressedButtons[index]) - 1)
            }
          }
          if (type != 2) {
            console.info(`HSTS mouse type=${type} button=${button} mask=${mouseEvent.mask} raw=${event.x},${event.y} px=${mouseEvent.x},${mouseEvent.y}`)
          }
          if (button == 1 && this.lastTouchTime != 0 &&
              Date.now() - this.lastTouchTime <= 80 &&
              Math.abs(mouseEvent.x - this.lastTouchX) <= 24 &&
              Math.abs(mouseEvent.y - this.lastTouchY) <= 24) {
            // Duplicate of the touch event ArkUI delivered just before.
            if (type != 2) {
              console.info(`HSTS dedupe mouse type=${type} px=${mouseEvent.x},${mouseEvent.y}`)
            }
            return
          }
          plugin.inputMouse(mouseEvent);
        })
        .onAxisEvent((event) => {
          if (!event.scrollStep) {
            return;
          }
          let ctx = this.getUIContext()
          let value = event.getVerticalAxisValue()
          if (value != 0) {
            let mouseEvent: SimplifiedMouseEvent = {
              type: this.convertMouseAction(MouseAction.Press),
              button: value > 0 ? 5 : 4, // 5: WHEEL_DOWN, 4: WHEEL_UP
              mask: 0,
              x: ctx.vp2px(event.x),
              y: ctx.vp2px(event.y),
            };
            plugin.inputMouse(mouseEvent);
            mouseEvent.type = this.convertMouseAction(MouseAction.Release);
            plugin.inputMouse(mouseEvent);
          }
          value = event.getHorizontalAxisValue()
          if (value != 0) {
            let mouseEvent: SimplifiedMouseEvent = {
              type: this.convertMouseAction(MouseAction.Press),
              button: value > 0 ? 7 : 6, // 7: WHEEL_RIGHT, 4: WHEEL_LEFT
              mask: 0,
              x: ctx.vp2px(event.x),
              y: ctx.vp2px(event.y),
            };
            plugin.inputMouse(mouseEvent);
            mouseEvent.type = this.convertMouseAction(MouseAction.Release);
            plugin.inputMouse(mouseEvent);
          }
        })
        .width('100%')
        .height('100%')
        .expandSafeArea([SafeAreaType.SYSTEM])
      if (this.permissionDenied) {
        Column() {
          Text('需要「下载目录」读写权限')
            .fontSize(22)
            .fontColor('#FFFFFF')
            .fontWeight(FontWeight.Bold)
            .margin({ bottom: 12 })
          Text('读取 Download/HSL 中的游戏数据需要该权限，否则会黑屏。')
            .fontSize(15)
            .fontColor('#CCCCCC')
            .textAlign(TextAlign.Center)
            .margin({ bottom: 20 })
          Button('授权并继续')
            .fontSize(16)
            .backgroundColor('#CF0A2C')
            .onClick(() => {
              this.retryPermission()
            })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#E6000000')
      } else if (this.setupError.length > 0) {
        Column() {
          Column({ space: 12 }) {
            Text('引擎运行时加载失败')
              .fontSize(22)
              .fontColor('#FFFFFF')
              .fontWeight(FontWeight.Bold)
              .textAlign(TextAlign.Center)

            if (this.isWritableCodeMemoryError(this.setupError)) {
              Text('当前应用签名未授予 ALLOW_WRITABLE_CODE_MEMORY 内核权限，系统拦截了 CoreCLR 运行时可执行内存映射。请使用包含该 ACL 的开发者签名（DevEco Studio / HoKit）重新签名安装。')
                .fontSize(14)
                .fontColor('#F5C469')
                .lineHeight(20)
                .textAlign(TextAlign.Center)
            }

            Scroll() {
              Text(this.setupError)
                .fontSize(11)
                .fontFamily('monospace')
                .fontColor('#D0D4DC')
                .copyOption(CopyOptions.LocalDevice)
                .wordBreak(WordBreak.BREAK_ALL)
                .width('100%')
            }
            .width('100%')
            .constraintSize({ maxHeight: 160 })
            .padding(12)
            .borderRadius(8)
            .backgroundColor('#0D0F13')
            .border({ width: 1, color: '#24FFFFFF' })
            .scrollBar(BarState.Auto)

            Button('返回启动器')
              .fontSize(16)
              .fontColor('#FFFFFF')
              .backgroundColor('#CF0A2C')
              .height(40)
              .padding({ left: 24, right: 24 })
              .onClick(() => {
                try {
                  this.context.terminateSelf()
                } catch (err) {
                  hilog.warn(DOMAIN, TAG, 'terminateSelf failed: %{public}s', JSON.stringify(err))
                }
              })
          }
          .width('88%')
          .constraintSize({ maxWidth: 560 })
          .padding(22)
          .borderRadius(12)
          .backgroundColor('#16181D')
          .border({ width: 1, color: '#2EFFFFFF' })
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .padding(20)
        .backgroundColor('#E6000000')
      }
    }
    .width('100%')
    .height('100%')
    .expandSafeArea([SafeAreaType.SYSTEM])
    .onKeyEvent((event) => {
      let code = mapKeyCode(event.keyCode);
      if (code == 0) {
        return;
      }
      let keyEvent: SimplifiedKeyEvent = {
        code: code,
        unicode: event.unicode ? event.unicode! : 0,
        pressed: event.type == KeyType.Down,
        alt: event.getModifierKeyState ? event.getModifierKeyState(['alt']) : false,
        ctrl: event.getModifierKeyState ? event.getModifierKeyState(['ctrl']) : false,
        shift: event.getModifierKeyState ? event.getModifierKeyState(['shift']) : false,
        meta: event.metaKey != 0,
      };
      plugin.inputKey(keyEvent);
    })
  }
}

function mapKeyCode(keyCode: KeyCode): number {
  const SPECIAL = (1 << 22);

  switch (keyCode) {
    // Special keys
    case KeyCode.KEYCODE_ESCAPE:
      return SPECIAL | 0x01; // Key::ESCAPE
    case KeyCode.KEYCODE_TAB:
      return SPECIAL | 0x02; // Key::TAB
    case KeyCode.KEYCODE_DEL:
      return SPECIAL | 0x04; // Key::BACKSPACE
    case KeyCode.KEYCODE_ENTER:
      return SPECIAL | 0x05; // Key::ENTER
    case KeyCode.KEYCODE_NUMPAD_ENTER:
      return SPECIAL | 0x06; // Key::KP_ENTER
    case KeyCode.KEYCODE_INSERT:
      return SPECIAL | 0x07; // Key::INSERT
    case KeyCode.KEYCODE_FORWARD_DEL:
      return SPECIAL | 0x08; // Key::KEY_DELETE
    case KeyCode.KEYCODE_BREAK:
      return SPECIAL | 0x09; // Key::PAUSE
    case KeyCode.KEYCODE_PRINT:
      return SPECIAL | 0x0A; // Key::PRINT
    case KeyCode.KEYCODE_SYSRQ:
      return SPECIAL | 0x0B; // Key::SYSREQ
    case KeyCode.KEYCODE_MOVE_HOME:
      return SPECIAL | 0x0D; // Key::HOME
    case KeyCode.KEYCODE_MOVE_END:
      return SPECIAL | 0x0E; // Key::END
    case KeyCode.KEYCODE_DPAD_LEFT:
      return SPECIAL | 0x0F; // Key::LEFT
    case KeyCode.KEYCODE_DPAD_UP:
      return SPECIAL | 0x10; // Key::UP
    case KeyCode.KEYCODE_DPAD_RIGHT:
      return SPECIAL | 0x11; // Key::RIGHT
    case KeyCode.KEYCODE_DPAD_DOWN:
      return SPECIAL | 0x12; // Key::DOWN
    case KeyCode.KEYCODE_PAGE_UP:
      return SPECIAL | 0x13; // Key::PAGEUP
    case KeyCode.KEYCODE_PAGE_DOWN:
      return SPECIAL | 0x14; // Key::PAGEDOWN
    case KeyCode.KEYCODE_SHIFT_LEFT:
    case KeyCode.KEYCODE_SHIFT_RIGHT:
      return SPECIAL | 0x15; // Key::SHIFT
    case KeyCode.KEYCODE_CTRL_LEFT:
    case KeyCode.KEYCODE_CTRL_RIGHT:
      return SPECIAL | 0x16; // Key::CTRL
    case KeyCode.KEYCODE_META_LEFT:
    case KeyCode.KEYCODE_META_RIGHT:
      return SPECIAL | 0x17; // Key::META
    case KeyCode.KEYCODE_ALT_LEFT:
    case KeyCode.KEYCODE_ALT_RIGHT:
      return SPECIAL | 0x18; // Key::ALT
    case KeyCode.KEYCODE_CAPS_LOCK:
      return SPECIAL | 0x19; // Key::CAPSLOCK
    case KeyCode.KEYCODE_NUM_LOCK:
      return SPECIAL | 0x1A; // Key::NUMLOCK
    case KeyCode.KEYCODE_SCROLL_LOCK:
      return SPECIAL | 0x1B; // Key::SCROLLLOCK

  // Function keys
    case KeyCode.KEYCODE_F1:
      return SPECIAL | 0x1C; // Key::F1
    case KeyCode.KEYCODE_F2:
      return SPECIAL | 0x1D; // Key::F2
    case KeyCode.KEYCODE_F3:
      return SPECIAL | 0x1E; // Key::F3
    case KeyCode.KEYCODE_F4:
      return SPECIAL | 0x1F; // Key::F4
    case KeyCode.KEYCODE_F5:
      return SPECIAL | 0x20; // Key::F5
    case KeyCode.KEYCODE_F6:
      return SPECIAL | 0x21; // Key::F6
    case KeyCode.KEYCODE_F7:
      return SPECIAL | 0x22; // Key::F7
    case KeyCode.KEYCODE_F8:
      return SPECIAL | 0x23; // Key::F8
    case KeyCode.KEYCODE_F9:
      return SPECIAL | 0x24; // Key::F9
    case KeyCode.KEYCODE_F10:
      return SPECIAL | 0x25; // Key::F10
    case KeyCode.KEYCODE_F11:
      return SPECIAL | 0x26; // Key::F11
    case KeyCode.KEYCODE_F12:
      return SPECIAL | 0x27; // Key::F12
    case KeyCode.KEYCODE_F13:
      return SPECIAL | 0x28; // Key::F13
    case KeyCode.KEYCODE_F14:
      return SPECIAL | 0x29; // Key::F14
    case KeyCode.KEYCODE_F15:
      return SPECIAL | 0x2A; // Key::F15
    case KeyCode.KEYCODE_F16:
      return SPECIAL | 0x2B; // Key::F16
    case KeyCode.KEYCODE_F17:
      return SPECIAL | 0x2C; // Key::F17
    case KeyCode.KEYCODE_F18:
      return SPECIAL | 0x2D; // Key::F18
    case KeyCode.KEYCODE_F19:
      return SPECIAL | 0x2E; // Key::F19
    case KeyCode.KEYCODE_F20:
      return SPECIAL | 0x2F; // Key::F20
    case KeyCode.KEYCODE_F21:
      return SPECIAL | 0x30; // Key::F21
    case KeyCode.KEYCODE_F22:
      return SPECIAL | 0x31; // Key::F22
    case KeyCode.KEYCODE_F23:
      return SPECIAL | 0x32; // Key::F23
    case KeyCode.KEYCODE_F24:
      return SPECIAL | 0x33; // Key::F24

  // Keypad keys
    case KeyCode.KEYCODE_NUMPAD_MULTIPLY:
      return SPECIAL | 0x81; // Key::KP_MULTIPLY
    case KeyCode.KEYCODE_NUMPAD_DIVIDE:
      return SPECIAL | 0x82; // Key::KP_DIVIDE
    case KeyCode.KEYCODE_NUMPAD_SUBTRACT:
      return SPECIAL | 0x83; // Key::KP_SUBTRACT
    case KeyCode.KEYCODE_NUMPAD_DOT:
      return SPECIAL | 0x84; // Key::KP_PERIOD
    case KeyCode.KEYCODE_NUMPAD_ADD:
      return SPECIAL | 0x85; // Key::KP_ADD
    case KeyCode.KEYCODE_NUMPAD_0:
      return SPECIAL | 0x86; // Key::KP_0
    case KeyCode.KEYCODE_NUMPAD_1:
      return SPECIAL | 0x87; // Key::KP_1
    case KeyCode.KEYCODE_NUMPAD_2:
      return SPECIAL | 0x88; // Key::KP_2
    case KeyCode.KEYCODE_NUMPAD_3:
      return SPECIAL | 0x89; // Key::KP_3
    case KeyCode.KEYCODE_NUMPAD_4:
      return SPECIAL | 0x8A; // Key::KP_4
    case KeyCode.KEYCODE_NUMPAD_5:
      return SPECIAL | 0x8B; // Key::KP_5
    case KeyCode.KEYCODE_NUMPAD_6:
      return SPECIAL | 0x8C; // Key::KP_6
    case KeyCode.KEYCODE_NUMPAD_7:
      return SPECIAL | 0x8D; // Key::KP_7
    case KeyCode.KEYCODE_NUMPAD_8:
      return SPECIAL | 0x8E; // Key::KP_8
    case KeyCode.KEYCODE_NUMPAD_9:
      return SPECIAL | 0x8F; // Key::KP_9

  // Menu and navigation
    case KeyCode.KEYCODE_MENU:
      return SPECIAL | 0x42; // Key::MENU
    case KeyCode.KEYCODE_HELP:
      return SPECIAL | 0x45; // Key::HELP
    case KeyCode.KEYCODE_BACK:
      return SPECIAL | 0x48; // Key::BACK
    case KeyCode.KEYCODE_FORWARD:
      return SPECIAL | 0x49; // Key::FORWARD
    case KeyCode.KEYCODE_STOP:
      return SPECIAL | 0x4A; // Key::STOP
    case KeyCode.KEYCODE_REFRESH:
      return SPECIAL | 0x4B; // Key::REFRESH

  // Volume and media keys
    case KeyCode.KEYCODE_VOLUME_DOWN:
      return SPECIAL | 0x4C; // Key::VOLUMEDOWN
    case KeyCode.KEYCODE_VOLUME_MUTE:
    case KeyCode.KEYCODE_MUTE:
      return SPECIAL | 0x4D; // Key::VOLUMEMUTE
    case KeyCode.KEYCODE_VOLUME_UP:
      return SPECIAL | 0x4E; // Key::VOLUMEUP
    case KeyCode.KEYCODE_MEDIA_PLAY:
    case KeyCode.KEYCODE_MEDIA_PLAY_PAUSE:
      return SPECIAL | 0x54; // Key::MEDIAPLAY
    case KeyCode.KEYCODE_MEDIA_STOP:
      return SPECIAL | 0x55; // Key::MEDIASTOP
    case KeyCode.KEYCODE_MEDIA_PREVIOUS:
      return SPECIAL | 0x56; // Key::MEDIAPREVIOUS
    case KeyCode.KEYCODE_MEDIA_NEXT:
      return SPECIAL | 0x57; // Key::MEDIANEXT
    case KeyCode.KEYCODE_MEDIA_RECORD:
      return SPECIAL | 0x58; // Key::MEDIARECORD
    case KeyCode.KEYCODE_SEARCH:
      return SPECIAL | 0x5B; // Key::SEARCH

  // Printable characters - Numbers
    case KeyCode.KEYCODE_0:
      return 0x0030; // Key::KEY_0
    case KeyCode.KEYCODE_1:
      return 0x0031; // Key::KEY_1
    case KeyCode.KEYCODE_2:
      return 0x0032; // Key::KEY_2
    case KeyCode.KEYCODE_3:
      return 0x0033; // Key::KEY_3
    case KeyCode.KEYCODE_4:
      return 0x0034; // Key::KEY_4
    case KeyCode.KEYCODE_5:
      return 0x0035; // Key::KEY_5
    case KeyCode.KEYCODE_6:
      return 0x0036; // Key::KEY_6
    case KeyCode.KEYCODE_7:
      return 0x0037; // Key::KEY_7
    case KeyCode.KEYCODE_8:
      return 0x0038; // Key::KEY_8
    case KeyCode.KEYCODE_9:
      return 0x0039; // Key::KEY_9

  // Letters A-Z
    case KeyCode.KEYCODE_A:
      return 0x0041; // Key::A
    case KeyCode.KEYCODE_B:
      return 0x0042; // Key::B
    case KeyCode.KEYCODE_C:
      return 0x0043; // Key::C
    case KeyCode.KEYCODE_D:
      return 0x0044; // Key::D
    case KeyCode.KEYCODE_E:
      return 0x0045; // Key::E
    case KeyCode.KEYCODE_F:
      return 0x0046; // Key::F
    case KeyCode.KEYCODE_G:
      return 0x0047; // Key::G
    case KeyCode.KEYCODE_H:
      return 0x0048; // Key::H
    case KeyCode.KEYCODE_I:
      return 0x0049; // Key::I
    case KeyCode.KEYCODE_J:
      return 0x004A; // Key::J
    case KeyCode.KEYCODE_K:
      return 0x004B; // Key::K
    case KeyCode.KEYCODE_L:
      return 0x004C; // Key::L
    case KeyCode.KEYCODE_M:
      return 0x004D; // Key::M
    case KeyCode.KEYCODE_N:
      return 0x004E; // Key::N
    case KeyCode.KEYCODE_O:
      return 0x004F; // Key::O
    case KeyCode.KEYCODE_P:
      return 0x0050; // Key::P
    case KeyCode.KEYCODE_Q:
      return 0x0051; // Key::Q
    case KeyCode.KEYCODE_R:
      return 0x0052; // Key::R
    case KeyCode.KEYCODE_S:
      return 0x0053; // Key::S
    case KeyCode.KEYCODE_T:
      return 0x0054; // Key::T
    case KeyCode.KEYCODE_U:
      return 0x0055; // Key::U
    case KeyCode.KEYCODE_V:
      return 0x0056; // Key::V
    case KeyCode.KEYCODE_W:
      return 0x0057; // Key::W
    case KeyCode.KEYCODE_X:
      return 0x0058; // Key::X
    case KeyCode.KEYCODE_Y:
      return 0x0059; // Key::Y
    case KeyCode.KEYCODE_Z:
      return 0x005A; // Key::Z

  // Punctuation and symbols
    case KeyCode.KEYCODE_SPACE:
      return 0x0020; // Key::SPACE
    case KeyCode.KEYCODE_COMMA:
      return 0x002C; // Key::COMMA
    case KeyCode.KEYCODE_PERIOD:
      return 0x002E; // Key::PERIOD
    case KeyCode.KEYCODE_MINUS:
      return 0x002D; // Key::MINUS
    case KeyCode.KEYCODE_EQUALS:
      return 0x003D; // Key::EQUAL
    case KeyCode.KEYCODE_LEFT_BRACKET:
      return 0x005B; // Key::BRACKETLEFT
    case KeyCode.KEYCODE_RIGHT_BRACKET:
      return 0x005D; // Key::BRACKETRIGHT
    case KeyCode.KEYCODE_BACKSLASH:
      return 0x005C; // Key::BACKSLASH
    case KeyCode.KEYCODE_SEMICOLON:
      return 0x003B; // Key::SEMICOLON
    case KeyCode.KEYCODE_APOSTROPHE:
      return 0x0027; // Key::APOSTROPHE
    case KeyCode.KEYCODE_GRAVE:
      return 0x0060; // Key::QUOTELEFT
    case KeyCode.KEYCODE_SLASH:
      return 0x002F; // Key::SLASH
    case KeyCode.KEYCODE_AT:
      return 0x0040; // Key::AT
    case KeyCode.KEYCODE_PLUS:
      return 0x002B; // Key::PLUS
    case KeyCode.KEYCODE_STAR:
      return 0x002A; // Key::ASTERISK
    case KeyCode.KEYCODE_POUND:
      return 0x0023; // Key::NUMBERSIGN
    default:
      return 0; // Return 0 for unmapped keys
  }
}
