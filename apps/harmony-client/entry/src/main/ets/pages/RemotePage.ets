import { router, window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { vibrator } from '@kit.SensorServiceKit';
import { util } from '@kit.ArkTS';
import { DeviceStore, SavedComputer } from '../model/DeviceStore';
import { UpdateManager } from '../model/UpdateManager';

interface RemoteRouteParams {
  endpoint: string;
  code: string;
  trustedPub: string;
  name?: string;
  relayUrl?: string;
  roomId?: string;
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

  getSeedHex(): string {
    return DeviceStore.getSeedHexSync(this.ctx);
  }

  saveSeedHex(hex: string): void {
    DeviceStore.saveSeedHexSync(this.ctx, hex);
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
      const devId = String(obj['deviceID'] ?? '');
      const relayUrl = String(obj['relayUrl'] ?? '');
      const roomId = String(obj['roomId'] ?? '') || devId.replace(/\s+/g, '').toLowerCase();
      if (pub.length === 64 && (ep.length > 0 || roomId.length > 0)) {
        const dev = new SavedComputer(
          pub,
          String(obj['name'] ?? (ep || roomId)),
          ep,
          devId,
          Date.now(),
          relayUrl,
          roomId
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
  private exiting: boolean = false;
  private localBundleHtml: string = '';
  @State targetUrl: string = '';
  @State endpoint: string = '';

  private loadControllerHtml(ctx: common.UIAbilityContext): string {
    const ota = UpdateManager.readLocalBundleIfNewer(ctx);
    if (ota.length > 0) {
      return ota;
    }
    try {
      const bytes = ctx.resourceManager.getRawFileContentSync('mobile/index.html');
      const decoder = util.TextDecoder.create('utf-8');
      return decoder.decodeToString(bytes);
    } catch {
      return '';
    }
  }

  aboutToAppear(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.bridge = new HarmonyJSBridge(ctx);
    // Serve local/OTA controller HTML instantly (0ms) so 5G/remote Wi-Fi NEVER hangs on unreachable LAN IP!
    this.localBundleHtml = this.loadControllerHtml(ctx);
    const params = router.getParams() as RemoteRouteParams | undefined;
    const ep = DeviceStore.normalizeEndpoint(params?.endpoint ?? '');
    this.endpoint = ep;
    const code = (params?.code ?? '').trim();
    const trustedPub = (params?.trustedPub ?? '').trim();
    const name = (params?.name ?? '').trim();
    const relayUrl = (params?.relayUrl ?? '').trim().replace(/\/+$/, '');
    const roomId = (params?.roomId ?? '').trim().replace(/\s+/g, '').toLowerCase();

    const hashParts: string[] = [];
    if (trustedPub.length === 64) {
      hashParts.push(`trusted=${encodeURIComponent(trustedPub)}`);
    } else if (code.length > 0) {
      hashParts.push(`code=${encodeURIComponent(code)}`);
      hashParts.push('auto=1');
    }
    if (ep.length > 0) {
      hashParts.push(`host=${encodeURIComponent(ep)}`);
    }
    if (name.length > 0) {
      hashParts.push(`name=${encodeURIComponent(name)}`);
    }
    if (relayUrl.length > 0) {
      hashParts.push(`relay=${encodeURIComponent(relayUrl)}`);
    }
    if (roomId.length > 0) {
      hashParts.push(`room=${encodeURIComponent(roomId)}`);
    }
    const hash = hashParts.length > 0 ? `#${hashParts.join('&')}` : '';
    const originHost = ep.length > 0 ? ep : 'luxian.local';
    this.targetUrl = `https://${originHost}/mobile?native=1${hash}`;
  }

  // Intercept Huawei Pura Max system right-swipe back so Mac/Windows restores screen in <50ms!
  onBackPress(): boolean {
    if (this.exiting) {
      return true;
    }
    this.exiting = true;
    this.triggerImmediateExit();
    setTimeout(() => {
      router.back();
    }, 65);
    return true;
  }

  aboutToDisappear(): void {
    if (!this.exiting) {
      this.exiting = true;
      this.triggerImmediateExit();
    }
    const win = AppStorage.get<window.Window>('mainWindow');
    if (win) {
      win.setWindowKeepScreenOn(false).catch(() => {});
      win.setPreferredOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED).catch(() => {});
    }
  }

  private triggerImmediateExit(): void {
    try {
      this.controller.runJavaScript('if(window.__luxianImmediateExit){window.__luxianImmediateExit();}').catch(() => {});
    } catch {}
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
            methodList: [
              'getFoldInfo',
              'getSeedHex',
              'saveSeedHex',
              'setKeepScreenOn',
              'setOrientation',
              'vibrate',
              'saveDevice',
              'closeRemote'
            ],
            controller: this.controller
          })
          .onSslErrorEventReceive((event) => {
            if (DeviceStore.isPrivateLANHost(this.endpoint) || this.endpoint.length === 0) {
              event.handler.handleConfirm();
            } else {
              event.handler.handleCancel();
            }
          })
          .onInterceptRequest((event) => {
            // Serve embedded/OTA mobile controller instantaneously under the computer's HTTPS origin:
            // - On home Wi-Fi: same-origin LAN /challenge responds in ~15ms -> direct LAN WebRTC!
            // - On 5G / other Wi-Fi: 0ms page load, LAN probe fails fast -> auto WSS MQTT WAN route!
            if (this.localBundleHtml.length > 0 && event && event.request.isMainFrame()) {
              const reqUrl = event.request.getRequestUrl();
              if (reqUrl.includes('/mobile')) {
                const resp = new WebResourceResponse();
                resp.setResponseData(this.localBundleHtml);
                resp.setResponseEncoding('utf-8');
                resp.setResponseMimeType('text/html');
                resp.setResponseCode(200);
                resp.setReasonMessage('OK');
                resp.setResponseIsReady(true);
                return resp;
              }
            }
            return null;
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
