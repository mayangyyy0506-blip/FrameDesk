import { router } from '@kit.ArkUI';
import { common, Want } from '@kit.AbilityKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { DeviceStore, SavedComputer } from '../model/DeviceStore';
import { APP_NATIVE_VERSION, UpdateCheckResult, UpdateManager } from '../model/UpdateManager';

@Entry
@Component
struct Index {
  @StorageProp('foldStatus') foldStatus: string = 'folded';
  @StorageProp('winWidthVp') winWidthVp: number = 390;
  @StorageProp('safeTopVp') safeTopVp: number = 0;
  @StorageProp('safeBottomVp') safeBottomVp: number = 0;
  @StorageProp('safeLeftVp') safeLeftVp: number = 0;
  @StorageProp('safeRightVp') safeRightVp: number = 0;

  @State computers: SavedComputer[] = [];
  @State addrInput: string = '';
  @State codeInput: string = '';
  @State relayInput: string = '';
  @State roomInput: string = '';
  @State notice: string = '';
  @State noticeError: boolean = false;
  @State currentVersion: string = APP_NATIVE_VERSION;
  @State updateChecking: boolean = false;
  @State updateDownloading: boolean = false;
  @State updateResult: UpdateCheckResult | null = null;
  @State updateStatusText: string = '';

  aboutToAppear(): void {
    this.refreshList();
    this.loadVersionAndSilentCheck();
  }

  onPageShow(): void {
    this.refreshList();
  }

  private async loadVersionAndSilentCheck(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.currentVersion = await UpdateManager.getCurrentVersion(ctx);
    const res = await UpdateManager.checkForUpdate(ctx);
    if (res.ok && (res.hasHotUpdate || res.hasNativeUpdate)) {
      this.updateResult = res;
    }
  }

  private async manualCheckUpdate(): Promise<void> {
    if (this.updateChecking || this.updateDownloading) {
      return;
    }
    this.updateChecking = true;
    this.updateStatusText = '正在联网检查最新版本…';
    const ctx = getContext(this) as common.UIAbilityContext;
    const res = await UpdateManager.checkForUpdate(ctx);
    this.updateChecking = false;
    this.updateResult = res;
    if (!res.ok) {
      this.updateStatusText = res.error;
    } else if (res.hasHotUpdate) {
      this.updateStatusText = `发现新版本 v${res.latestVersion}，点下方按钮直接手机在线更新（免连电脑）！`;
    } else if (res.hasNativeUpdate) {
      this.updateStatusText = `发现原生外壳新版 v${res.latestVersion}（含图标/系统级更新），可下载 .hap 升级。`;
    } else {
      this.updateStatusText = `当前已是最新版本 v${res.currentVersion}`;
    }
  }

  private async runHotUpdate(): Promise<void> {
    const res = this.updateResult;
    if (!res || !res.bundleUrl || this.updateDownloading) {
      return;
    }
    this.updateDownloading = true;
    this.updateStatusText = `正在在线下载核心更新 v${res.latestVersion}…`;
    const ctx = getContext(this) as common.UIAbilityContext;
    try {
      const ok = await UpdateManager.applyHotUpdate(ctx, res.bundleUrl, res.latestVersion);
      if (ok) {
        this.currentVersion = await UpdateManager.getCurrentVersion(ctx);
        res.hasHotUpdate = false;
        this.updateStatusText = `✅ 已免电脑更新至 v${this.currentVersion}，下次进入控屏立即生效！`;
      } else {
        this.updateStatusText = '更新包校验失败，已保留原版本，请稍后重试。';
      }
    } catch {
      this.updateStatusText = '在线下载失败，请检查网络连接后重试。';
    }
    this.updateDownloading = false;
  }

  private openExternalUrl(url: string): void {
    if (!url) {
      return;
    }
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: url
      };
      ctx.startAbility(want).catch(() => {});
    } catch {}
  }

  private isUnfoldedLayout(): boolean {
    return this.foldStatus === 'expanded' || this.foldStatus === 'half_folded' || this.winWidthVp >= 520;
  }

  private async refreshList(): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.computers = await DeviceStore.load(ctx);
  }

  private async scanQRCode(): Promise<void> {
    try {
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.QR_CODE],
        enableMultiMode: false,
        enableAlbum: true
      };
      const result: scanBarcode.ScanResult = await scanBarcode.startScanForResult(getContext(this), options);
      const parsed = DeviceStore.parseScannedQR(result.originalValue ?? '');
      if (!parsed || !parsed.endpoint) {
        this.showNotice('未识别到有效的璐线二维码', true);
        return;
      }
      this.addrInput = parsed.endpoint;
      this.codeInput = parsed.code;
      this.relayInput = parsed.relayUrl;
      this.roomInput = parsed.roomId;
      this.openRemote(parsed.endpoint, parsed.code, '', parsed.relayUrl, parsed.roomId, false);
    } catch {
      this.showNotice('已取消扫码，也可在下方手动输入电脑地址和控制码', false);
    }
  }

  private connectManual(forceWAN: boolean): void {
    const ep = DeviceStore.normalizeEndpoint(this.addrInput);
    const pin = this.codeInput.replace(/[\s-]/g, '').toLowerCase();
    const relay = this.relayInput.trim();
    const room = this.roomInput.trim();
    if (forceWAN) {
      if (!relay || !room) {
        this.showNotice('外网 5G 直连需填写中继地址与电脑房间号', true);
        return;
      }
      this.openRemote(ep, pin, '', relay, room, true);
      return;
    }
    if (!ep) {
      this.showNotice('请输入电脑局域网 IP 地址（例如 192.168.1.10）', true);
      return;
    }
    if (!DeviceStore.isPrivateLANHost(ep)) {
      this.showNotice('请输入局域网私网 IPv4 地址（192.168.x.x / 10.x.x.x / 172.16-31.x.x）', true);
      return;
    }
    if (pin.length > 0 && pin.length !== 20 && pin.length !== 64) {
      this.showNotice('控制码应为 20 位或 64 位字符', true);
      return;
    }
    this.openRemote(ep, pin, '', relay, room, false);
  }

  private openRemote(
    endpoint: string,
    code: string,
    trustedPub: string,
    relayUrl: string,
    roomId: string,
    preferWAN: boolean
  ): void {
    this.notice = '';
    router.pushUrl({
      url: 'pages/RemotePage',
      params: {
        endpoint: endpoint,
        code: code,
        trustedPub: trustedPub,
        relayUrl: relayUrl,
        roomId: roomId,
        preferWAN: preferWAN
      }
    }).catch(() => {
      this.showNotice('无法打开远程控制页面', true);
    });
  }

  private async removeComputer(pubKey: string): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.computers = await DeviceStore.remove(ctx, pubKey);
  }

  private showNotice(msg: string, isErr: boolean): void {
    this.notice = msg;
    this.noticeError = isErr;
  }

  @Builder
  trustedCard() {
    Column({ space: 12 }) {
      Row() {
        Text('已信任电脑（免码直连）')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor('#F8FAFC')
        Blank()
        Text(`${this.computers.length} 台`)
          .fontSize(12)
          .fontColor('#94A3B8')
      }
      .width('100%')

      if (this.computers.length === 0) {
        Text('首次扫码或输入电脑 20 位控制码并批准后，电脑会自动保存在这里；若电脑已开启外网穿透，出门切 5G 也能一键直连。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor('#94A3B8')
          .width('100%')
      } else {
        ForEach(this.computers, (item: SavedComputer) => {
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Column({ space: 3 }) {
                Text(item.name || item.endpoint)
                  .fontSize(14)
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#FFFFFF')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(`${item.endpoint}${item.relayUrl ? ' · 支持5G穿透' : ''}`)
                  .fontSize(11)
                  .fontColor('#94A3B8')
                  .maxLines(1)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Button('局域网直连')
                .height(36)
                .fontSize(12.5)
                .fontWeight(FontWeight.Bold)
                .backgroundColor('#2B63EB')
                .fontColor('#FFFFFF')
                .borderRadius(10)
                .onClick(() => this.openRemote(item.endpoint, '', item.pubKey, item.relayUrl, item.roomId, false))

              Button('删')
                .height(36)
                .fontSize(12)
                .backgroundColor('#33DC2626')
                .fontColor('#FCA5A5')
                .borderRadius(10)
                .onClick(() => this.removeComputer(item.pubKey))
            }
            .width('100%')

            if (item.relayUrl.length > 0 && item.roomId.length > 0) {
              Button('🌐 5G / 跨网直连家里电脑')
                .width('100%')
                .height(36)
                .fontSize(12.5)
                .fontWeight(FontWeight.Bold)
                .backgroundColor('#1E3A8A')
                .fontColor('#DBEAFE')
                .borderRadius(9)
                .onClick(() => this.openRemote(item.endpoint, '', item.pubKey, item.relayUrl, item.roomId, true))
            }
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#18243E')
          .borderRadius(13)
        }, (item: SavedComputer) => item.pubKey)
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor('#121B2F')
    .borderRadius(18)
    .border({ width: 1, color: '#1AFFFFFF' })
  }

  @Builder
  connectCard() {
    Column({ space: 10 }) {
      Text('连接电脑（Windows / Mac）')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor('#F8FAFC')
        .width('100%')

      Button('📷 扫码直连电脑（推荐）')
        .width('100%')
        .height(48)
        .fontSize(15)
        .fontWeight(FontWeight.Bold)
        .backgroundColor('#2B63EB')
        .fontColor('#FFFFFF')
        .borderRadius(13)
        .onClick(() => this.scanQRCode())

      TextInput({ placeholder: '局域网地址，例如 192.168.1.10', text: this.addrInput })
        .height(42)
        .backgroundColor('#090F1C')
        .fontColor('#FFFFFF')
        .placeholderColor('#64748B')
        .borderRadius(11)
        .onChange((val: string) => { this.addrInput = val; })

      TextInput({ placeholder: '20 位控制码（已信任电脑可留空）', text: this.codeInput })
        .height(42)
        .backgroundColor('#090F1C')
        .fontColor('#FFFFFF')
        .placeholderColor('#64748B')
        .borderRadius(11)
        .onChange((val: string) => { this.codeInput = val; })

      TextInput({ placeholder: '可选：5G 外网中继地址 (https://xxx.workers.dev)', text: this.relayInput })
        .height(40)
        .fontSize(12.5)
        .backgroundColor('#090F1C')
        .fontColor('#FFFFFF')
        .placeholderColor('#64748B')
        .borderRadius(10)
        .onChange((val: string) => { this.relayInput = val; })

      TextInput({ placeholder: '可选：电脑房间号（16 位字符）', text: this.roomInput })
        .height(40)
        .fontSize(12.5)
        .backgroundColor('#090F1C')
        .fontColor('#FFFFFF')
        .placeholderColor('#64748B')
        .borderRadius(10)
        .onChange((val: string) => { this.roomInput = val; })

      Row({ space: 8 }) {
        Button('局域网连接')
          .layoutWeight(1)
          .height(44)
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .backgroundColor('#1D4ED8')
          .fontColor('#FFFFFF')
          .borderRadius(12)
          .onClick(() => this.connectManual(false))

        Button('5G 跨网连接')
          .layoutWeight(1)
          .height(44)
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .backgroundColor('#1E3A8A')
          .fontColor('#DBEAFE')
          .borderRadius(12)
          .onClick(() => this.connectManual(true))
      }
      .width('100%')

      if (this.notice.length > 0) {
        Text(this.notice)
          .fontSize(12.5)
          .fontColor(this.noticeError ? '#FECACA' : '#BFDBFE')
          .backgroundColor(this.noticeError ? '#26DC2626' : '#203B82F6')
          .padding(10)
          .borderRadius(10)
          .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor('#121B2F')
    .borderRadius(18)
    .border({ width: 1, color: '#1AFFFFFF' })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Row({ space: 10 }) {
          Image($r('app.media.icon'))
            .width(this.isUnfoldedLayout() ? 46 : 40)
            .height(this.isUnfoldedLayout() ? 46 : 40)
            .borderRadius(12)
            .objectFit(ImageFit.Cover)

          Column({ space: 3 }) {
            Text('璐线 · 鸿蒙版')
              .fontSize(this.isUnfoldedLayout() ? 22 : 19)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFF')
            Text(`v${this.currentVersion} · 华为 Pura Max 专属适配`)
              .fontSize(11.5)
              .fontColor('#94A3B8')
          }
          .alignItems(HorizontalAlign.Start)

          Blank()

          Button(this.updateChecking ? '检查中…' : '联网更新')
            .height(32)
            .fontSize(11.5)
            .fontWeight(FontWeight.Bold)
            .backgroundColor(this.updateResult && this.updateResult.hasHotUpdate ? '#22C55E' : '#2B2B63EB')
            .fontColor('#FFFFFF')
            .borderRadius(999)
            .onClick(() => this.manualCheckUpdate())
        }
        .width('100%')

        if (this.updateStatusText.length > 0 || (this.updateResult !== null && (this.updateResult.hasHotUpdate || this.updateResult.hasNativeUpdate))) {
          Column({ space: 8 }) {
            Text(this.updateStatusText.length > 0
              ? this.updateStatusText
              : `发现云端新版 v${this.updateResult?.latestVersion ?? ''}，支持手机端直接在线热更新！`)
              .fontSize(12.5)
              .lineHeight(18)
              .fontColor('#DBEAFE')
              .width('100%')

            Row({ space: 8 }) {
              if (this.updateResult && this.updateResult.hasHotUpdate) {
                Button(this.updateDownloading ? '正在下载更新…' : `一键在线热更新 v${this.updateResult.latestVersion}`)
                  .layoutWeight(1)
                  .height(38)
                  .fontSize(13)
                  .fontWeight(FontWeight.Bold)
                  .backgroundColor('#22C55E')
                  .fontColor('#FFFFFF')
                  .borderRadius(10)
                  .enabled(!this.updateDownloading)
                  .onClick(() => this.runHotUpdate())
              }
              if (this.updateResult && this.updateResult.hasNativeUpdate && this.updateResult.hapUrl.length > 0) {
                Button('下载原生 .hap')
                  .height(38)
                  .fontSize(12.5)
                  .fontWeight(FontWeight.Medium)
                  .backgroundColor('#1E3A8A')
                  .fontColor('#DBEAFE')
                  .borderRadius(10)
                  .onClick(() => this.openExternalUrl(this.updateResult?.hapUrl ?? ''))
              }
            }
            .width('100%')
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#162447')
          .borderRadius(14)
          .border({ width: 1, color: '#443B82F6' })
        }

        if (this.isUnfoldedLayout()) {
          Row({ space: 14 }) {
            Column() { this.trustedCard() }.layoutWeight(1)
            Column() { this.connectCard() }.layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
        } else {
          this.trustedCard()
          this.connectCard()
        }

        Column({ space: 6 }) {
          Text('纯手指手势（三层物理防误触）')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#E2E8F0')
            .width('100%')
          Text('• 单指（默认指哪点哪）：轻点左键、按住拖动、长按右键\n• 双指专属：双指轻点右键、双指滑动鼠标滚轮（绝不误放大）\n• 三指专属：三指张合无级放大 1.0×~4.0×、三指拖动平移视野\n• 右滑退出控屏时电脑瞬间恢复亮屏；悬浮球仅停靠左右安全区且支持震动开关')
            .fontSize(12)
            .lineHeight(20)
            .fontColor('#94A3B8')
            .width('100%')
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#121B2F')
        .borderRadius(16)
        .border({ width: 1, color: '#1AFFFFFF' })
      }
      .width('100%')
      .constraintSize({ maxWidth: 860 })
      .padding({
        top: this.safeTopVp + 14,
        bottom: this.safeBottomVp + 24,
        left: this.safeLeftVp + (this.isUnfoldedLayout() ? 20 : 12),
        right: this.safeRightVp + (this.isUnfoldedLayout() ? 20 : 12)
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#090F1C')
    .scrollBar(BarState.Off)
  }
}
