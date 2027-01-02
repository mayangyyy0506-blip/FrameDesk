import { RelayProfile } from '../model/RelayProfile';
import { KeyboardAvoidMode, router, window } from '@kit.ArkUI';
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { inputMethod } from '@kit.IMEKit';
import { vibrator } from '@kit.SensorServiceKit';
import { connection, socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { DeviceStore, SavedComputer } from '../model/DeviceStore';
import { ImmersiveBarManager } from '../model/ImmersiveBarManager';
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
    const left = AppStorage.get<number>('safeLeftVp') ?? 0;
    const right = AppStorage.get<number>('safeRightVp') ?? 0;
    // In RemotePage immersive desktop mode, top status bar & bottom Dock bar auto-hide, so top/bottom insets are 0!
    return JSON.stringify({ status, width, height, top: 0, bottom: 0, left, right });
  }

  getSeedHex(): string {
    return DeviceStore.getSeedHexSync(this.ctx);
  }

  saveSeedHex(hex: string): void {
    DeviceStore.saveSeedHexSync(this.ctx, hex);
  }

  setKeepScreenOn(on: boolean): void {
    ImmersiveBarManager.setKeepScreenOn(!!on, this.ctx);
  }

  setOrientation(mode: string): void {
    ImmersiveBarManager.setOrientation(mode, this.ctx);
  }

  setImmersive(on: boolean): void {
    if (on) {
      ImmersiveBarManager.enterRemoteDesktop(this.ctx);
    } else {
      ImmersiveBarManager.exitRemoteDesktop(this.ctx);
    }
  }

  getBarDiag(): string {
    return ImmersiveBarManager.getDiagnostics();
  }

  notifyEdgeTouch(): void {
    ImmersiveBarManager.notifyEdgeTouch();
  }

  notifyDesktopTouch(): void {
    ImmersiveBarManager.notifyDesktopTouch();
  }

  hideKeyboard(): void {
    try {
      inputMethod.getController().stopInputSession().catch(() => {});
    } catch {}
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
  @StorageProp('keyboardChangeSeq') @Watch('onKeyboardHeightChanged') keyboardChangeSeq: number = 0;

  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: HarmonyJSBridge | null = null;
  private exiting: boolean = false;
  private localBundleHtml: string = '';
  private useLocalIntercept: boolean = false;
  private wanFallbackUrl: string = '';
  private switchedToWAN: boolean = false;
  private lanLoadTimer: number = -1;
  @State targetUrl: string = '';
  @State endpoint: string = '';
  @State probeText: string = '正在选择最优网络线路…';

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

  private isCellularOnly(): boolean {
    try {
      const netHandle = connection.getDefaultNetSync();
      if (!netHandle || netHandle.netId === 0) {
        return false;
      }
      const caps = connection.getNetCapabilitiesSync(netHandle);
      const bearers = caps.bearerTypes ?? [];
      const hasWifi = bearers.includes(connection.NetBearType.BEARER_WIFI) ||
        bearers.includes(connection.NetBearType.BEARER_ETHERNET);
      const hasCellular = bearers.includes(connection.NetBearType.BEARER_CELLULAR);
      return hasCellular && !hasWifi;
    } catch {
      return false;
    }
  }

  private async probeLANReachable(endpoint: string): Promise<boolean> {
    if (!endpoint || !DeviceStore.isPrivateLANHost(endpoint)) {
      return false;
    }
    // Instant 0ms fast-path on 5G/4G cellular: never waste time probing a home LAN IP!
    if (this.isCellularOnly()) {
      return false;
    }
    const colon = endpoint.indexOf(':');
    const host = colon >= 0 ? endpoint.substring(0, colon) : endpoint;
    const port = colon >= 0 ? Number(endpoint.substring(colon + 1)) : 47988;
    if (!host || host === 'luxian.local' || Number.isNaN(port) || port <= 0) {
      return false;
    }
    const tcp = socket.constructTCPSocketInstance();
    try {
      await tcp.connect({
        address: { address: host, port: port, family: 1 },
        timeout: 550
      });
      tcp.close().catch(() => {});
      return true;
    } catch {
      tcp.close().catch(() => {});
      return false;
    }
  }

  private applyRemoteKeyboardMode(enableOverlay: boolean): void {
    try {
      this.getUIContext().setKeyboardAvoidMode(enableOverlay ? KeyboardAvoidMode.NONE : KeyboardAvoidMode.OFFSET);
    } catch {}
  }

  aboutToAppear(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    ImmersiveBarManager.enterRemoteDesktop(ctx);
    this.applyRemoteKeyboardMode(true);
    this.bridge = new HarmonyJSBridge(ctx);
    this.localBundleHtml = this.loadControllerHtml(ctx);
    const params = router.getParams() as RemoteRouteParams | undefined;
    this.resolveAndLoad(params);
  }

  onPageShow(): void {
    if (!this.exiting) {
      const ctx = getContext(this) as common.UIAbilityContext;
      ImmersiveBarManager.enterRemoteDesktop(ctx);
      this.applyRemoteKeyboardMode(true);
    }
  }

  private async resolveAndLoad(params: RemoteRouteParams | undefined): Promise<void> {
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
    const baseHash = hashParts.join('&');
    const originHost = ep.length > 0 ? ep : 'luxian.local';
    const wanHash = baseHash.length > 0 ? `#${baseHash}&wan=1` : '#wan=1';
    this.wanFallbackUrl = `https://${originHost}/mobile?native=1&route=wan${wanHash}`;

    // Fast 650ms native TCP probe:
    // - On home Wi-Fi (~5ms): load live HTTPS directly so onSslErrorEventReceive accepts LAN cert!
    // - On 5G / other Wi-Fi: intercept locally (0ms) under same originHost (keeps saved Ed25519 key) + wan=1!
    const lanOK = await this.probeLANReachable(ep);
    if (this.exiting) {
      return;
    }
    if (lanOK) {
      this.useLocalIntercept = false;
      this.switchedToWAN = false;
      this.probeText = '局域网已就绪，正在进入…';
      const lanHash = baseHash.length > 0 ? `#${baseHash}` : '';
      this.targetUrl = `https://${ep}/mobile?native=1${lanHash}`;
      ImmersiveBarManager.reinforceHide();
      // Hard 2.2s watchdog: if another Wi-Fi shares 192.168.1.x or TLS stalls, auto-switch to local WAN bundle!
      this.clearLanLoadTimer();
      this.lanLoadTimer = setTimeout(() => {
        if (!this.exiting && !this.switchedToWAN && this.wanFallbackUrl.length > 0) {
          this.switchToWANFallback();
        }
      }, 2200);
    } else {
      this.useLocalIntercept = true;
      this.switchedToWAN = true;
      this.probeText = '已切换 5G / 跨网直连通道…';
      this.targetUrl = this.wanFallbackUrl;
      ImmersiveBarManager.reinforceHide();
    }
  }

  private clearLanLoadTimer(): void {
    if (this.lanLoadTimer !== -1) {
      clearTimeout(this.lanLoadTimer);
      this.lanLoadTimer = -1;
    }
  }

  private switchToWANFallback(): void {
    if (this.switchedToWAN || this.wanFallbackUrl.length === 0) {
      return;
    }
    this.clearLanLoadTimer();
    this.useLocalIntercept = true;
    this.switchedToWAN = true;
    try {
      this.controller.loadUrl(this.wanFallbackUrl);
    } catch {}
  }

  // Intercept Huawei Pura Max system right-swipe back so Mac/Windows restores screen in <50ms!
  onBackPress(): boolean {
    if (this.exiting) {
      return true;
    }
    this.exiting = true;
    this.triggerImmediateExit();
    ImmersiveBarManager.exitRemoteDesktop();
    setTimeout(() => {
      router.back();
    }, 65);
    return true;
  }

  aboutToDisappear(): void {
    this.clearLanLoadTimer();
    if (!this.exiting) {
      this.exiting = true;
      this.triggerImmediateExit();
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    ImmersiveBarManager.setKeepScreenOn(false, ctx);
    ImmersiveBarManager.setOrientation('auto', ctx);
    ImmersiveBarManager.exitRemoteDesktop(ctx);
    this.applyRemoteKeyboardMode(false);
  }

  private triggerImmediateExit(): void {
    try {
      this.controller.runJavaScript('if(window.__luxianImmediateExit){window.__luxianImmediateExit();}').catch(() => {});
    } catch {}
  }

  private onKeyboardHeightChanged(): void {
    const kbVp = AppStorage.get<number>('keyboardHeightVp') ?? 0;
    const script = `if(window.__luxianKeyboardHeight){window.__luxianKeyboardHeight(${kbVp});}`;
    try {
      this.controller.runJavaScript(script).catch(() => {});
    } catch {}
  }

  private onFoldMetricsUpdated(): void {
    if (!this.exiting) {
      ImmersiveBarManager.reinforceHide();
    }
    const status = AppStorage.get<string>('foldStatus') ?? 'folded';
    const w = AppStorage.get<number>('winWidthVp') ?? 390;
    const h = AppStorage.get<number>('winHeightVp') ?? 844;
    const left = AppStorage.get<number>('safeLeftVp') ?? 0;
    const right = AppStorage.get<number>('safeRightVp') ?? 0;
    const script = `if(window.__luxianFoldChange){window.__luxianFoldChange(${JSON.stringify(status)},${w},${h},0,0,${left},${right});}`;
    try {
      this.controller.runJavaScript(script).catch(() => {});
    } catch {}
  }

  build() {
    Stack() {
      if (this.targetUrl.length === 0) {
        Column({ space: 12 }) {
          LoadingProgress()
            .width(42)
            .height(42)
            .color('#60A5FA')
          Text(this.probeText)
            .fontSize(14)
            .fontColor('#CBD5E1')
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor('#090F1C')
      }
      if (this.targetUrl.length > 0 && this.bridge !== null) {
        Web({ src: this.targetUrl, controller: this.controller })
          .width('100%')
          .height('100%')
          .backgroundColor('#000000')
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .mediaPlayGestureAccess(false)
          .zoomAccess(false)
          .keyboardAvoidMode(WebKeyboardAvoidMode.OVERLAYS_CONTENT)
          .expandSafeArea(
            [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT, SafeAreaType.KEYBOARD],
            [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
          )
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
              'setImmersive',
              'getBarDiag',
              'notifyEdgeTouch',
              'notifyDesktopTouch',
              'hideKeyboard',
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
            // Only intercept locally in WAN mode (when LAN is unreachable).
            // In LAN mode, let ArkWeb load directly over HTTPS so onSslErrorEventReceive caches the LAN cert!
            if (this.useLocalIntercept && this.localBundleHtml.length > 0 && event && event.request.isMainFrame()) {
              const reqUrl = event.request.getRequestUrl();
              if (reqUrl.includes('/mobile')) {
                const resp = new WebResourceResponse();
                // Supply the profile only to the locally intercepted controller.
                // No credential getter is exposed to LAN pages or subframes.
                const expected = this.wanFallbackUrl.split('#')[0];
                const profile = reqUrl.split('#')[0] === expected ? RelayProfile.read() : '';
                let html = this.localBundleHtml;
                if (profile.length > 0 && this.switchedToWAN) {
                  const encoded = encodeURIComponent(profile);
                  html = html.replace('/*PRIVATE_TURN*/""', '"' + encoded + '"');
                }
                resp.setResponseData(html);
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
          .onErrorReceive((event) => {
            if (!this.switchedToWAN && this.wanFallbackUrl.length > 0 && event && event.request.isMainFrame()) {
              this.switchToWANFallback();
            }
          })
          .onPageEnd(() => {
            this.clearLanLoadTimer();
            ImmersiveBarManager.reinforceHide();
            this.onFoldMetricsUpdated();
          })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#000000')
    .expandSafeArea(
      [SafeAreaType.SYSTEM, SafeAreaType.CUTOUT, SafeAreaType.KEYBOARD],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END]
    )
  }
}
