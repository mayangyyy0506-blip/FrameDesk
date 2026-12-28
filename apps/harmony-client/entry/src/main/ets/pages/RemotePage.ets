import { router, window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { vibrator } from '@kit.SensorServiceKit';
import { DeviceStore, SavedComputer } from '../model/DeviceStore';

class RemoteRouteParams {
  endpoint: string = '';
  code: string = '';
  trustedPub: string = '';
}

class HarmonyJSBridge {
  private ctx: common.UIAbilityContext;

  constructor(ctx: common.UIAbilityContext) {
    this.ctx = ctx;
  }

  getFoldInfo(): string {
    const status = AppStorage.get<string>('foldStatus') ?? 'folded';
    const width = AppStorage.get<number>('winWidthVp') ?? 390;
    const height = AppStorage.get<number>('winHeightVp') ?? 844;
    const top = AppStorage.get<number>('safeTopVp') ?? 0;
    const bottom = AppStorage.get<number>('safeBottomVp') ?? 0;
    const left = AppStorage.get<number>('safeLeftVp') ?? 0;
    const right = AppStorage.get<number>('safeRightVp') ?? 0;
    return JSON.stringify({ status, width, height, top, bottom, left, right });
  }

  setKeepScreenOn(on: boolean): void {
    const win = AppStorage.get<window.Window>('mainWindow');
    if (win) {
      win.setWindowKeepScreenOn(!!on).catch(() => {});
    }
  }

  setOrientation(mode: string): void {
    const win = AppStorage.get<window.Window>('mainWindow');
    if (!win) {
      return;
    }
    let orient = window.Orientation.AUTO_ROTATION_RESTRICTED;
    if (mode === 'landscape') {
      orient = window.Orientation.AUTO_ROTATION_LANDSCAPE;
    } else if (mode === 'portrait') {
      orient = window.Orientation.PORTRAIT;
    }
    win.setPreferredOrientation(orient).catch(() => {});
  }

  vibrate(ms: number): void {
    try {
      const duration = Math.max(5, Math.min(80, Math.round(ms || 12)));
      vibrator.startVibration({ type: 'time', duration: duration }, { id: 0, usage: 'touch' }).catch(() => {});
    } catch {}
  }

  saveDevice(rawJson: string): void {
    try {
      const obj = JSON.parse(rawJson) as Record<string, Object>;
      const pub = String(obj['pubKey'] ?? '').toLowerCase();
      const ep = String(obj['endpoint'] ?? '');
      if (pub.length === 64 && ep.length > 0) {
        const dev = new SavedComputer(
          pub,
          String(obj['name'] ?? ep),
          ep,
          String(obj['deviceID'] ?? ''),
          Date.now()
        );
        DeviceStore.upsert(this.ctx, dev).catch(() => {});
      }
    } catch {}
  }

  closeRemote(): void {
    router.back();
  }
}

@Entry
@Component
struct RemotePage {
  @StorageProp('foldChangeSeq') @Watch('onFoldMetricsUpdated') foldChangeSeq: number = 0;

  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: HarmonyJSBridge | null = null;
  @State targetUrl: string = '';
  @State endpoint: string = '';

  aboutToAppear(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.bridge = new HarmonyJSBridge(ctx);
    const params = router.getParams() as RemoteRouteParams | undefined;
    const ep = DeviceStore.normalizeEndpoint(params?.endpoint ?? '');
    this.endpoint = ep;
    const code = (params?.code ?? '').trim();
    const trustedPub = (params?.trustedPub ?? '').trim();
    let hash = '';
    if (trustedPub.length === 64) {
      hash = `#trusted=${encodeURIComponent(trustedPub)}`;
    } else if (code.length > 0) {
      hash = `#code=${encodeURIComponent(code)}`;
    }
    this.targetUrl = `https://${ep}/mobile?native=1${hash}`;
  }

  aboutToDisappear(): void {
    const win = AppStorage.get<window.Window>('mainWindow');
    if (win) {
      win.setWindowKeepScreenOn(false).catch(() => {});
      win.setPreferredOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED).catch(() => {});
    }
  }

  private onFoldMetricsUpdated(): void {
    const status = AppStorage.get<string>('foldStatus') ?? 'folded';
    const w = AppStorage.get<number>('winWidthVp') ?? 390;
    const h = AppStorage.get<number>('winHeightVp') ?? 844;
    const top = AppStorage.get<number>('safeTopVp') ?? 0;
    const bottom = AppStorage.get<number>('safeBottomVp') ?? 0;
    const left = AppStorage.get<number>('safeLeftVp') ?? 0;
    const right = AppStorage.get<number>('safeRightVp') ?? 0;
    const script = `if(window.__luxianFoldChange){window.__luxianFoldChange(${JSON.stringify(status)},${w},${h},${top},${bottom},${left},${right});}`;
    try {
      this.controller.runJavaScript(script).catch(() => {});
    } catch {}
  }

  build() {
    Stack() {
      if (this.targetUrl.length > 0 && this.bridge !== null) {
        Web({ src: this.targetUrl, controller: this.controller })
          .width('100%')
          .height('100%')
          .backgroundColor('#000000')
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .mediaPlayGestureAccess(false)
          .zoomAccess(false)
          .mixedMode(MixedMode.None)
          .javaScriptProxy({
            object: this.bridge,
            name: 'LuXianHarmony',
            methodList: ['getFoldInfo', 'setKeepScreenOn', 'setOrientation', 'vibrate', 'saveDevice', 'closeRemote'],
            controller: this.controller
          })
          .onSslErrorEventReceive((event) => {
            // Accept self-signed TLS 1.3 cert strictly for private LAN hosts;
            // cryptographic identity is verified via Ed25519 challenge-response.
            if (DeviceStore.isPrivateLANHost(this.endpoint)) {
              event.handler.handleConfirm();
            } else {
              event.handler.handleCancel();
            }
          })
          .onPageEnd(() => {
            this.onFoldMetricsUpdated();
          })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
  }
}
