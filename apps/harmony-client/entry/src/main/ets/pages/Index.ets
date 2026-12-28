import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { DeviceStore, SavedComputer } from '../model/DeviceStore';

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

  aboutToAppear(): void {
    this.refreshList();
  }

  onPageShow(): void {
    this.refreshList();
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
        Row() {
          Column({ space: 3 }) {
            Text('璐线 · 鸿蒙版')
              .fontSize(this.isUnfoldedLayout() ? 24 : 20)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFF')
            Text('华为 Pura Max 展开/合盖高清自适应 · 支持 5G 跨网')
              .fontSize(12)
              .fontColor('#94A3B8')
          }
          .alignItems(HorizontalAlign.Start)

          Blank()

          Text(this.isUnfoldedLayout() ? '展开大屏态' : '合盖外屏态')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor('#93C5FD')
            .backgroundColor('#2B2B63EB')
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .borderRadius(999)
        }
        .width('100%')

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
