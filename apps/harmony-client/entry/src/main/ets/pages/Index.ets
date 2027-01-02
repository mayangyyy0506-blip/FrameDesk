import { RelayProfile } from '../model/RelayProfile';
import { KeyboardAvoidMode, router, window } from '@kit.ArkUI';
import { common, Want } from '@kit.AbilityKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { DeviceStore, SavedComputer } from '../model/DeviceStore';
import { ImmersiveBarManager } from '../model/ImmersiveBarManager';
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

  @State relayExpanded: boolean = false;
  @State relaySet: boolean = false;
  @State relayAddress: string = '';
  @State relayAccount: string = '';
  @State relayPassword: string = '';
  @State relayMessage: string = '';
  @State computers: SavedComputer[] = [];
  @State addrInput: string = '';
  @State codeInput: string = '';
  @State notice: string = '';
  @State noticeError: boolean = false;
  @State currentVersion: string = APP_NATIVE_VERSION;
  @State updateChecking: boolean = false;
  @State manualChecking: boolean = false;
  @State updateDownloading: boolean = false;
  @State updateProgress: number = 0;
  @State updateCompleted: boolean = false;
  @State updateFailed: boolean = false;
  @State updateResult: UpdateCheckResult | null = null;
  @State updateStatusText: string = '';
  @State checkSlow: boolean = false;
  @State pendingDeleteComputer: SavedComputer | null = null;
  private checkSequence: number = 0;
  private lastAutoCheckAt: number = 0;

  aboutToAppear(): void {
    this.relaySet = RelayProfile.read().length > 0;
    this.refreshList();
    this.autoCheckAndUpdate(true);
  }

  onPageShow(): void {
    const ctx = getContext(this) as common.UIAbilityContext;
    ImmersiveBarManager.exitRemoteDesktop(ctx);
    try { this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.OFFSET); } catch {}
    this.refreshList();
    // Automatically re-check when user returns to Home (throttled every 60s) so updates apply hands-free!
    if (Date.now() - this.lastAutoCheckAt > 60000) {
      this.autoCheckAndUpdate(true);
    }
  }

  private async autoCheckAndUpdate(isAuto: boolean): Promise<void> {
    if (this.updateChecking || this.updateDownloading) {
      return;
    }
    const sequence = ++this.checkSequence;
    this.checkSlow = false;
    const timer = setTimeout(() => {
      if (this.checkSequence === sequence && this.updateChecking) {
        this.checkSlow = true;
      }
    }, 3500);
    this.lastAutoCheckAt = Date.now();
    this.updateChecking = true;
    this.manualChecking = !isAuto;
    this.updateFailed = false;
    this.updateCompleted = false;
    if (!isAuto) {
      this.updateProgress = 10;
      this.updateStatusText = '正在联网检查最新版本…';
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    let res = new UpdateCheckResult();
    try {
      res = await UpdateManager.checkForUpdate(ctx);
    } catch {
      res.error = '无法检查更新，仍可使用当前版本';
    } finally {
      clearTimeout(timer);
    }
    if (sequence !== this.checkSequence) {
      return;
    }
    this.currentVersion = res.currentVersion;
    this.updateChecking = false;
    this.manualChecking = false;
    this.updateResult = res;

    if (!res.ok) {
      if (!isAuto) {
        this.updateFailed = true;
        this.updateProgress = 0;
        this.updateStatusText = res.error || '本次未能检查更新，可以继续使用当前版本。';
      }
      return;
    }

    if (res.hasHotUpdate) {
      // Zero-touch automatic update with live progress bar ONLY when a genuinely newer version exists!
      await this.runHotUpdate(isAuto);
      return;
    }

    if (!isAuto) {
      this.updateProgress = 100;
      this.updateCompleted = true;
      if (res.hasNativeUpdate) {
        this.updateStatusText = `核心已是最新，另有原生外壳新版 v${res.latestVersion} 可按需下载 .hap`;
      } else {
        this.updateStatusText = `✅ 当前已是最新版本 v${res.currentVersion}`;
      }
    }
  }

  private manualCheckUpdate(): void {
    this.autoCheckAndUpdate(false);
  }

  private async runHotUpdate(isAuto: boolean = false): Promise<void> {
    const res = this.updateResult;
    const urls = res && res.bundleUrls.length > 0 ? res.bundleUrls : (res && res.bundleUrl ? [res.bundleUrl] : []);
    if (!res || urls.length === 0 || this.updateDownloading) {
      return;
    }
    this.updateDownloading = true;
    this.updateFailed = false;
    this.updateCompleted = false;
    this.updateProgress = 12;
    this.updateStatusText = isAuto
      ? `发现新版 v${res.latestVersion}，正在自动更新…`
      : `正在下载更新 v${res.latestVersion}…`;
    const ctx = getContext(this) as common.UIAbilityContext;
    try {
      const ok = await UpdateManager.applyHotUpdate(
        ctx,
        urls,
        res.latestVersion,
        (pct: number, stage: string) => {
          this.updateProgress = pct;
          this.updateStatusText = stage;
        }
      );
      if (ok) {
        this.currentVersion = await UpdateManager.getCurrentVersion(ctx);
        res.hasHotUpdate = false;
        this.updateProgress = 100;
        this.updateCompleted = true;
        this.updateStatusText = `已更新至 v${this.currentVersion}`;
        await new Promise<void>((resolve) => {
          setTimeout(() => { resolve(); }, 650);
        });
      } else {
        this.updateFailed = true;
        this.updateProgress = 0;
        this.updateStatusText = '自动更新校验失败，已保留原版本，点下方按钮重试';
      }
    } catch {
      this.updateFailed = true;
      this.updateProgress = 0;
      this.updateStatusText = '在线更新下载失败，请检查网络后点击重试';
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
      if (!parsed || (!parsed.endpoint && !parsed.roomId)) {
        this.showNotice('未识别到有效的璐线二维码', true);
        return;
      }
      this.addrInput = parsed.endpoint || parsed.roomId;
      this.codeInput = parsed.code;
      this.openRemote(parsed.endpoint, parsed.code, '', '', parsed.relayUrl, parsed.roomId);
    } catch {
      this.showNotice('已取消扫码，也可在下方输入电脑地址或设备号连接', false);
    }
  }

  private connectManual(): void {
    const rawAddr = this.addrInput.trim();
    const pin = this.codeInput.replace(/[\s-]/g, '').toLowerCase();
    if (!rawAddr) {
      this.showNotice('请输入电脑局域网 IP（如 192.168.1.10）或 16 位跨网设备号', true);
      return;
    }
    if (pin.length > 0 && pin.length !== 20 && pin.length !== 64) {
      this.showNotice('控制码应为 20 位或 64 位字符', true);
      return;
    }
    if (DeviceStore.isRoomId(rawAddr)) {
      const room = rawAddr.replace(/\s+/g, '').toLowerCase();
      this.openRemote('', pin, '', '', '', room);
      return;
    }
    const ep = DeviceStore.normalizeEndpoint(rawAddr);
    if (!DeviceStore.isPrivateLANHost(ep)) {
      this.showNotice('请输入局域网 IP（192.168.x.x / 10.x.x.x）或 16 位电脑设备号', true);
      return;
    }
    this.openRemote(ep, pin, '', '', '', '');
  }

  private openRemote(
    endpoint: string,
    code: string,
    trustedPub: string,
    name: string,
    relayUrl: string,
    roomId: string
  ): void {
    if (this.updateChecking || this.updateDownloading) {
      return;
    }
    this.notice = '';
    router.pushUrl({
      url: 'pages/RemotePage',
      params: {
        endpoint: endpoint,
        code: code,
        trustedPub: trustedPub,
        name: name,
        relayUrl: relayUrl,
        roomId: roomId
      }
    }).catch(() => {
      this.showNotice('无法打开远程控制页面', true);
    });
  }

  private async removeComputer(pubKey: string): Promise<void> {
    const ctx = getContext(this) as common.UIAbilityContext;
    this.computers = await DeviceStore.remove(ctx, pubKey);
  }

  private requestRemoveComputer(item: SavedComputer): void {
    this.pendingDeleteComputer = item;
  }

  private async confirmRemoveComputer(): Promise<void> {
    const target = this.pendingDeleteComputer;
    this.pendingDeleteComputer = null;
    if (target) {
      await this.removeComputer(target.pubKey);
      this.showNotice(`已删除「${target.name || target.endpoint || target.roomId}」`, false);
    }
  }

  private showNotice(msg: string, isErr: boolean): void {
    this.notice = msg;
    this.noticeError = isErr;
  }

  @Builder
  trustedCard() {
    Column({ space: 12 }) {
      Row() {
        Text('我的电脑（一键自动直连）')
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
        Text('首次扫码配对并批准后，电脑会自动保存在这里。无论你在家连 Wi-Fi 还是出门用 5G / 异地 Wi-Fi，点一下「连接」自动直达。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor('#94A3B8')
          .width('100%')
      } else {
        ForEach(this.computers, (item: SavedComputer) => {
          Row({ space: 10 }) {
            Column({ space: 3 }) {
              Text(item.name || item.endpoint || item.roomId)
                .fontSize(15)
                .fontWeight(FontWeight.Bold)
                .fontColor('#FFFFFF')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text('Wi-Fi / 5G 自动切换 · 免码直连')
                .fontSize(11.5)
                .fontColor('#94A3B8')
                .maxLines(1)
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Button('连接')
              .height(38)
              .padding({ left: 18, right: 18 })
              .fontSize(13.5)
              .fontWeight(FontWeight.Bold)
              .backgroundColor('#2B63EB')
              .fontColor('#FFFFFF')
              .borderRadius(10)
              .onClick(() => this.openRemote(item.endpoint, '', item.pubKey, item.name, item.relayUrl, item.roomId))

            Button('删')
              .height(38)
              .fontSize(12)
              .backgroundColor('#33DC2626')
              .fontColor('#FCA5A5')
              .borderRadius(10)
              .onClick(() => this.requestRemoveComputer(item))
          }
          .width('100%')
          .padding(13)
          .backgroundColor('#18243E')
          .borderRadius(14)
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
      Text('添加新电脑（Windows / Mac）')
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor('#F8FAFC')
        .width('100%')

      Button('📷 扫码连接电脑（推荐）')
        .width('100%')
        .height(48)
        .fontSize(15)
        .fontWeight(FontWeight.Bold)
        .backgroundColor('#2B63EB')
        .fontColor('#FFFFFF')
        .borderRadius(13)
        .onClick(() => this.scanQRCode())

      TextInput({ placeholder: '电脑局域网 IP 或 16 位跨网设备号', text: this.addrInput })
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

      Button('连接电脑（自动识别局域网 / 5G）')
        .width('100%')
        .height(46)
        .fontSize(14.5)
        .fontWeight(FontWeight.Bold)
        .backgroundColor('#1D4ED8')
        .fontColor('#FFFFFF')
        .borderRadius(12)
        .onClick(() => this.connectManual())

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

  onBackPress(): boolean {
    if (this.pendingDeleteComputer !== null) {
      this.pendingDeleteComputer = null;
      return true;
    }
    return this.manualChecking || this.updateDownloading;
  }

  @Builder
  deleteConfirmDialog() {
    if (this.pendingDeleteComputer !== null) {
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor('#A6020617')
          .onClick(() => {
            this.pendingDeleteComputer = null;
          })

        Column({ space: 14 }) {
          Text('确认删除电脑')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor('#F8FAFC')

          Text(`确定要删除「${this.pendingDeleteComputer.name || this.pendingDeleteComputer.endpoint || this.pendingDeleteComputer.roomId}」吗？删除后需要重新扫码或输入控制码配对。`)
            .fontSize(14)
            .lineHeight(21)
            .fontColor('#CBD5E1')
            .textAlign(TextAlign.Center)

          Row({ space: 10 }) {
            Button('取消')
              .layoutWeight(1)
              .height(42)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .backgroundColor('#1E293B')
              .fontColor('#E2E8F0')
              .borderRadius(12)
              .onClick(() => {
                this.pendingDeleteComputer = null;
              })

            Button('确认删除')
              .layoutWeight(1)
              .height(42)
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .backgroundColor('#DC2626')
              .fontColor('#FFFFFF')
              .borderRadius(12)
              .onClick(() => {
                this.confirmRemoveComputer();
              })
          }
          .width('100%')
          .margin({ top: 4 })
        }
        .constraintSize({ maxWidth: 340 })
        .width('84%')
        .padding(22)
        .borderRadius(20)
        .border({ width: 1, color: '#334155' })
        .backgroundColor('#121F36')
      }
      .width('100%')
      .height('100%')
    }
  }

  @Builder
  updateDialog() {
    Column({ space: 16 }) {
      Image($r('app.media.icon'))
        .width(54)
        .height(54)
        .borderRadius(14)
      Text(this.manualChecking ? '正在检查更新' : (this.updateCompleted ? '更新完成' : '正在更新璐线'))
        .fontSize(22)
        .fontWeight(FontWeight.Bold)
        .fontColor('#F8FAFC')
      if (this.manualChecking) {
        LoadingProgress().width(32).height(32).color('#60A5FA')
        if (this.checkSlow) {
          Text('更新服务器响应较慢，可先使用当前版本。')
            .textAlign(TextAlign.Center)
            .fontSize(15)
            .fontColor('#CBD5E1')
          Button('先使用当前版本')
            .width('100%')
            .height(46)
            .backgroundColor('#244B87')
            .onClick(() => {
              if (this.manualChecking && !this.updateDownloading) {
                this.checkSequence++;
                this.updateChecking = false;
                this.manualChecking = false;
                this.updateProgress = 0;
                this.updateStatusText = '';
              }
            })
        }
      } else {
        Text(`${this.updateProgress}%`)
          .fontSize(32)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.updateCompleted ? '#4ADE80' : '#93C5FD')
        Progress({ value: this.updateProgress, total: 100, type: ProgressType.Linear })
          .width('100%')
          .height(8)
          .borderRadius(4)
          .color(this.updateCompleted ? '#22C55E' : '#3B82F6')
          .backgroundColor('#334155')
        Text(this.updateStatusText)
          .textAlign(TextAlign.Center)
          .fontSize(15)
          .lineHeight(22)
          .fontColor('#DBEAFE')
        Text(this.updateCompleted ? '正在进入首页…' : '请保持应用打开，完成后自动进入首页')
          .textAlign(TextAlign.Center)
          .fontSize(14)
          .fontColor('#B6C5DE')
      }
    }
    .constraintSize({ maxWidth: 380 })
    .width('88%')
    .padding(24)
    .borderRadius(22)
    .border({ width: 1, color: '#324564' })
    .backgroundColor('#121F36')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.manualChecking || this.updateDownloading) {
        // Keep interactive home controls out of the tree until installation finishes.
        Scroll() {
          Column() {
            this.updateDialog()
          }
          .width('100%')
          .padding({ top: this.safeTopVp + 12, bottom: this.safeBottomVp + 12 })
        }
        .width('100%')
        .height('100%')
        .align(Alignment.Center)
        .scrollBar(BarState.Off)
      } else {
        Column() {
          Column() {
            this.homeContent()
          }
          .width('100%')
          .layoutWeight(1)
          Text(`v${this.currentVersion}`)
            .fontSize(12)
            .fontColor('#A2B1C8')
            .textAlign(TextAlign.End)
            .width('100%')
            .padding({ top: 4, right: this.safeRightVp + 16, bottom: this.safeBottomVp + 8 })
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#090F1C')
      }
      this.deleteConfirmDialog()
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#070D19')
  }

  @Builder
  homeContent() {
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
            Text('局域网与跨网远程控制')
              .fontSize(11.5)
              .fontColor('#94A3B8')
          }
          .alignItems(HorizontalAlign.Start)

          Blank()

          Button('联网更新')
            .height(32)
            .fontSize(11.5)
            .fontWeight(FontWeight.Bold)
            .backgroundColor(this.updateCompleted ? '#16A34A' : (this.updateDownloading ? '#2563EB' : '#2B2B63EB'))
            .fontColor('#FFFFFF')
            .borderRadius(999)
            .enabled(!this.updateChecking && !this.updateDownloading)
            .onClick(() => this.manualCheckUpdate())
        }
        .width('100%')

        if (this.updateStatusText.length > 0 || this.updateDownloading || (this.updateResult !== null && this.updateResult.hasHotUpdate)) {
          Column({ space: 8 }) {
            Row() {
              Text(this.updateStatusText.length > 0
                ? this.updateStatusText
                : `正在自动更新至 v${this.updateResult?.latestVersion ?? ''}…`)
                .fontSize(12.5)
                .lineHeight(18)
                .fontColor(this.updateFailed ? '#FECACA' : (this.updateCompleted ? '#BBF7D0' : '#DBEAFE'))
                .layoutWeight(1)

              if (this.updateDownloading || this.updateProgress > 0) {
                Text(`${this.updateProgress}%`)
                  .fontSize(12)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(this.updateCompleted ? '#4ADE80' : '#60A5FA')
                  .margin({ left: 8 })
              }
            }
            .width('100%')

            if (this.updateDownloading || this.updateChecking || this.updateCompleted) {
              Progress({ value: this.updateProgress, total: 100, type: ProgressType.Linear })
                .width('100%')
                .height(6)
                .borderRadius(3)
                .color(this.updateCompleted ? '#22C55E' : '#3B82F6')
                .backgroundColor('#22FFFFFF')
            }

            if (this.updateFailed || (this.updateResult && this.updateResult.hasHotUpdate && !this.updateDownloading) || (this.updateResult && this.updateResult.hasNativeUpdate && this.updateResult.hapUrl.length > 0)) {
              Row({ space: 8 }) {
                if (this.updateFailed || (this.updateResult && this.updateResult.hasHotUpdate && !this.updateDownloading)) {
                  Button(this.updateFailed ? '重新尝试更新' : `立即更新 v${this.updateResult?.latestVersion ?? ''}`)
                    .layoutWeight(1)
                    .height(36)
                    .fontSize(12.5)
                    .fontWeight(FontWeight.Bold)
                    .backgroundColor('#22C55E')
                    .fontColor('#FFFFFF')
                    .borderRadius(10)
                    .onClick(() => {
                      if (this.updateResult && this.updateResult.hasHotUpdate) {
                        this.runHotUpdate(false);
                      } else {
                        this.manualCheckUpdate();
                      }
                    })
                }
                if (this.updateResult && this.updateResult.hasNativeUpdate && this.updateResult.hapUrl.length > 0) {
                  Button('下载原生 .hap')
                    .height(36)
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .backgroundColor('#1E3A8A')
                    .fontColor('#DBEAFE')
                    .borderRadius(10)
                    .onClick(() => this.openExternalUrl(this.updateResult?.hapUrl ?? ''))
                }
              }
              .width('100%')
            }
          }
          .width('100%')
          .padding(12)
          .backgroundColor(this.updateCompleted ? '#102A20' : (this.updateFailed ? '#2A1418' : '#162447'))
          .borderRadius(14)
          .border({ width: 1, color: this.updateCompleted ? '#5522C55E' : (this.updateFailed ? '#55EF4444' : '#443B82F6') })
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

        Column({ space: 10 }) {
          Button((this.relaySet ? '备用中继已配置' : '配置备用中继') + (this.relayExpanded ? '  ▴' : '  ▾'))
            .width('100%').height(38).fontSize(14).backgroundColor('#1D304F')
            .onClick(() => {
              this.relayExpanded = !this.relayExpanded;
              this.relayPassword = '';
              this.relayMessage = '';
            })
          if (this.relayExpanded) {
            Text('公司或公共 Wi-Fi 无法直连时使用。请填写服务商提供的 TURN 凭据，勿填写账号密码或管理密钥。凭据仅保存在此手机。')
              .fontSize(12).fontColor('#A2B1C8').width('100%')
            TextInput({ placeholder: 'turns:服务器域名:443?transport=tcp', text: this.relayAddress })
              .onChange((value: string) => { this.relayAddress = value; })
            TextInput({ placeholder: 'TURN 用户名', text: this.relayAccount })
              .onChange((value: string) => { this.relayAccount = value; })
            TextInput({ placeholder: 'TURN 凭据', text: this.relayPassword })
              .type(InputType.Password)
              .onChange((value: string) => { this.relayPassword = value; })
            Row({ space: 12 }) {
              Button('保存').layoutWeight(1).height(36).onClick(() => {
                if (RelayProfile.save(this.relayAddress, this.relayAccount, this.relayPassword)) {
                  this.relaySet = true;
                  this.relayPassword = '';
                  this.relayMessage = '已保存，跨网直连失败时自动尝试。';
                } else {
                  this.relayMessage = '保存失败，请核对 TURN 地址、端口与凭据。';
                }
              })
              Button('清除').layoutWeight(1).height(36).enabled(this.relaySet).backgroundColor('#374151')
                .onClick(() => {
                  if (RelayProfile.clear()) {
                    this.relaySet = false;
                    this.relayAddress = '';
                    this.relayAccount = '';
                    this.relayPassword = '';
                    this.relayMessage = '已清除';
                  } else {
                    this.relayMessage = '清除失败，请重试';
                  }
                })
            }.width('100%')
            if (this.relayMessage.length > 0) {
              Text(this.relayMessage).fontColor('#BFDBFE').fontSize(12)
            }
          }
        }.width('100%').padding(12).backgroundColor('#121B2F').borderRadius(16)
        Column({ space: 6 }) {
          Text('触控手势与网络切换')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor('#E2E8F0')
            .width('100%')
          Text('• 同一局域网优先直连，异地 Wi-Fi 或手机流量自动尝试跨网连接\n• 单指（默认指哪点哪）：轻点左键、双击可识别的输入框唤起键盘、按住拖动、长按右键\n• 双指专属：双指轻点右键、双指滑动滚轮（绝不误放大）\n• 三指专属：三指张合无级放大 1.0×~4.0×、三指拖动平移视野\n• 右滑退出控屏时电脑瞬间恢复亮屏；悬浮球仅停靠左右安全区')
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
        bottom: 12,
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
