//go:build windows && amd64

package desk

import (
	"context"
	"errors"
	"fmt"
	"runtime"
	"strings"
	"time"
	"unsafe"

	"framedesk/internal/trust"
	"golang.org/x/sys/windows"
)

const (
	accent    = 0xc15b29 // COLORREF, blue
	red       = 0x3541c0
	ink       = 0x42291b
	muted     = 0x806854
	width     = 900
	height    = 620
	sideW     = 212
	idle      = 0
	waiting   = 1
	asking    = 2
	streaming = 3
	stopping  = 4
	checking  = 5
)
const (
	address = 100 + iota
	begin
	copyCode
	shareInput
	shareAudio
	shareTrust
	accept
	reject
	finish
	diagnose
	cancelCheck
	trustedList
	connectTrustedBtn
	revokeTrust
	remoteAddrEdit
	remotePinEdit
	pasteInviteBtn
	mutualTrustCheck
	connectNewBtn
)

type Callbacks struct {
	DeviceName     string
	DeviceID       string
	Addresses      []string
	Bind           func(ip string) error
	OpenInvite     func() (string, error)
	CloseInvite    func()
	StopSession    func()
	Shutdown       func()
	Check          func(context.Context) string
	ListTrusted    func() []trust.Peer
	Revoke         func(pubKey string) error
	ConnectInvite  func(addr, code string, requestTrust bool) error
	ConnectTrusted func(peer trust.Peer) error
}

type window struct {
	instance, hwnd, white, panel, sidebarBg, brand, danger, body, small, title, code uintptr
	resources                                                                        []uintptr
	items                                                                            map[int]uintptr
	dpi, state                                                                       int
	cb                                                                               Callbacks
	stopCheck                                                                        context.CancelFunc
	invite, caption, details, ip                                                     string
	inviteExpires                                                                    time.Time
	trusted                                                                          []trust.Peer
	current                                                                          *request
	closing, hotkey                                                                  bool
}

func Run(cb Callbacks) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(done)
	w := &window{cb: cb, items: make(map[int]uintptr)}
	w.platformInit()
	defer func() {
		for _, obj := range w.resources {
			deleteObject.Call(obj)
		}
	}()
	if err := w.register(); err != nil {
		return err
	}
	const style = 0xca0000 | 0x02000000 // caption, system menu, minimize and clip children
	bounds := w.rect(0, 0, width, height)
	adjustRect.Call(uintptr(unsafe.Pointer(&bounds)), style, 0, 0)
	hwnd, _, err := createWindow.Call(0, uintptr(unsafe.Pointer(wide("FrameDeskHost"))), uintptr(unsafe.Pointer(wide("帧桥  ·  FrameDesk"))), style,
		0x80000000, 0, uintptr(bounds.right-bounds.left), uintptr(bounds.bottom-bounds.top), 0, 0, w.instance, 0)
	if hwnd == 0 {
		return err
	}
	w.hwnd = hwnd
	if !w.createControls() {
		destroyWindow.Call(hwnd)
		return errors.New("创建界面失败")
	}
	timer, _, _ := setTimer.Call(hwnd, 1, 60, 0)
	if timer == 0 {
		destroyWindow.Call(hwnd)
		return errors.New("无法启动计时器")
	}
	w.reloadTrusted()
	if len(w.cb.Addresses) > 0 {
		w.bindSelected()
	} else {
		w.reset("未发现局域网地址，请连接 Wi-Fi 或网线后重新打开。")
	}
	showWindow.Call(hwnd, 5)
	var msg windowMessage
	for {
		n, _, _ := getMessage.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
		if int32(n) <= 0 {
			break
		}
		if msg.id == 0x100 && msg.wp == 27 && w.state != idle {
			w.cancel()
			continue
		}
		if handled, _, _ := dialogMsg.Call(hwnd, uintptr(unsafe.Pointer(&msg))); handled != 0 {
			continue
		}
		translate.Call(uintptr(unsafe.Pointer(&msg)))
		dispatch.Call(uintptr(unsafe.Pointer(&msg)))
	}
	if w.cb.Shutdown != nil {
		w.cb.Shutdown()
	}
	runtime.KeepAlive(&msg)
	return nil
}

func (w *window) createControls() bool {
	add := func(id int, class, label string, x, y, dx, dy int, extra uintptr) {
		h, _, _ := createWindow.Call(0, uintptr(unsafe.Pointer(wide(class))), uintptr(unsafe.Pointer(wide(label))),
			0x40010000|extra, w.px(x), w.px(y), w.px(dx), w.px(dy), w.hwnd, uintptr(id), w.instance, 0)
		w.items[id] = h
		sendMessage.Call(h, 0x30, w.body, 0)
	}
	rx := sideW + 36 // right pane inner left x = 248

	// Card 1: Local Host (be controlled)
	add(address, "COMBOBOX", "", rx+18, 134, 240, 220, 0x200003)
	for _, addr := range w.cb.Addresses {
		sendMessage.Call(w.items[address], 0x143, 0, uintptr(unsafe.Pointer(wide(addr))))
	}
	sendMessage.Call(w.items[address], 0x14e, 0, 0)
	add(begin, "BUTTON", "生成本机控制码", rx+274, 130, 166, 36, 1)
	add(diagnose, "BUTTON", "画面自检", rx+452, 130, 146, 36, 0)
	add(copyCode, "BUTTON", "复制完整邀请", rx+18, 222, 168, 38, 1)

	// Card 2: Trusted devices (code-free direct connect)
	add(trustedList, "COMBOBOX", "", rx+18, 256, 354, 220, 0x200003)
	add(connectTrustedBtn, "BUTTON", "免码直连", rx+384, 252, 110, 34, 1)
	add(revokeTrust, "BUTTON", "撤销信任", rx+504, 252, 94, 34, 0)

	// Card 3: Pair new remote device (control Mac or another PC)
	add(pasteInviteBtn, "BUTTON", "粘贴完整邀请", rx+462, 336, 136, 30, 0)
	add(remoteAddrEdit, "EDIT", "", rx+18, 396, 260, 34, 0x00800080) // WS_BORDER | ES_AUTOHSCROLL
	add(remotePinEdit, "EDIT", "", rx+294, 396, 304, 34, 0x00800080)
	add(mutualTrustCheck, "BUTTON", "首次核验后双向信任此设备（下次免输控制码，并允许互控）", rx+18, 444, 560, 26, 3)
	sendMessage.Call(w.items[mutualTrustCheck], 0xf1, 1, 0)
	add(connectNewBtn, "BUTTON", "发起连接", rx+18, 480, 580, 42, 1)

	// Approval / active session controls
	add(shareInput, "BUTTON", "允许键盘与鼠标", rx+18, 252, 220, 28, 3)
	add(shareAudio, "BUTTON", "共享系统声音", rx+260, 252, 210, 28, 3)
	add(shareTrust, "BUTTON", "双向信任此设备（下次免输控制码）", rx+18, 290, 460, 28, 3)
	add(reject, "BUTTON", "拒绝", rx+18, 468, 140, 42, 0)
	add(accept, "BUTTON", "核对一致，开始共享", rx+378, 468, 220, 42, 1)
	add(finish, "BUTTON", "停止共享", rx+408, 468, 190, 42, 0)
	add(cancelCheck, "BUTTON", "停止自检", rx+408, 468, 190, 42, 0)

	for _, h := range w.items {
		if h == 0 {
			return false
		}
	}
	return true
}

func (w *window) reloadTrusted() {
	sendMessage.Call(w.items[trustedList], 0x14b, 0, 0)
	if w.cb.ListTrusted == nil {
		w.trusted = nil
	} else {
		w.trusted = w.cb.ListTrusted()
	}
	if len(w.trusted) == 0 {
		sendMessage.Call(w.items[trustedList], 0x143, 0, uintptr(unsafe.Pointer(wide("暂无已信任设备"))))
		sendMessage.Call(w.items[trustedList], 0x14e, 0, 0)
		enableWindow.Call(w.items[trustedList], 0)
		enableWindow.Call(w.items[connectTrustedBtn], 0)
		enableWindow.Call(w.items[revokeTrust], 0)
	} else {
		for _, p := range w.trusted {
			label := p.Name
			if p.LastAddr != "" {
				label = fmt.Sprintf("%s  (%s)", p.Name, p.LastAddr)
			}
			sendMessage.Call(w.items[trustedList], 0x143, 0, uintptr(unsafe.Pointer(wide(label))))
		}
		sendMessage.Call(w.items[trustedList], 0x14e, 0, 0)
		enableWindow.Call(w.items[trustedList], 1)
		enableWindow.Call(w.items[connectTrustedBtn], 1)
		enableWindow.Call(w.items[revokeTrust], 1)
	}
}

func (w *window) bindSelected() {
	pos, _, _ := sendMessage.Call(w.items[address], 0x147, 0, 0)
	if pos >= uintptr(len(w.cb.Addresses)) {
		return
	}
	ip := w.cb.Addresses[pos]
	if ip == w.ip {
		return
	}
	if err := w.cb.Bind(ip); err != nil {
		w.reset("监听失败：" + err.Error())
		return
	}
	w.ip = ip
	w.reset("已就绪：两端均可生成控制码或一键免码直连已信任设备。")
}

func (w *window) refresh() { invalidate.Call(w.hwnd, 0, 0) }
func (w *window) stage(state int) {
	w.state = state
	for id, h := range w.items {
		visible := state == idle && (id == begin || id == address || id == diagnose || id == trustedList || id == connectTrustedBtn || id == revokeTrust || id == remoteAddrEdit || id == remotePinEdit || id == pasteInviteBtn || id == mutualTrustCheck || id == connectNewBtn) ||
			state == checking && id == cancelCheck ||
			state == waiting && (id == copyCode || id == finish) ||
			state == asking && (id == reject || id == accept || id == shareAudio || id == shareInput || id == shareTrust) ||
			state == streaming && id == finish
		if visible {
			showWindow.Call(h, 5)
		} else {
			showWindow.Call(h, 0)
		}
	}
	if state == waiting {
		setWindowText.Call(w.items[finish], uintptr(unsafe.Pointer(wide("关闭控制码"))))
	} else if state == streaming {
		setWindowText.Call(w.items[finish], uintptr(unsafe.Pointer(wide("断开当前共享"))))
	}
	w.refresh()
}

func (w *window) reset(reason string) {
	if w.hotkey {
		unregisterHotkey.Call(w.hwnd, 1)
		w.hotkey = false
	}
	w.current = nil
	w.stopCheck = nil
	w.invite = ""
	w.inviteExpires = time.Time{}
	w.details = ""
	w.caption = reason
	if len(w.cb.Addresses) == 0 {
		w.caption = "未发现局域网地址，请连接 Wi-Fi 或网线后重新打开。"
		enableWindow.Call(w.items[begin], 0)
	}
	w.reloadTrusted()
	w.stage(idle)
	if w.closing {
		destroyWindow.Call(w.hwnd)
	}
}

func (w *window) cancel() {
	if w.state == idle || w.state == stopping {
		return
	}
	if w.state == checking {
		w.stage(stopping)
		w.stopCheck()
		return
	}
	if w.state == waiting {
		if w.cb.CloseInvite != nil {
			w.cb.CloseInvite()
		}
		w.reset("已关闭本机控制码。已信任设备仍可免码直连。")
		return
	}
	if w.current != nil {
		w.current.resolve(grant{})
		w.current = nil
		w.reset("已拒绝连接请求。")
		return
	}
	w.stage(stopping)
	if w.cb.StopSession != nil {
		w.cb.StopSession()
	}
}

func (w *window) command(id int) {
	switch {
	case w.state == idle && id == diagnose:
		answer, _ := windows.MessageBox(windows.HWND(w.hwnd), wide("将采集并编码约 4 秒主屏幕画面，仅在内存中处理。不会连接网络、保存画面、采集声音或控制键鼠。是否开始？"), wide("帧桥 · 本机画面自检"), 0x124)
		if answer != 6 || w.state != idle {
			return
		}
		ctx, cancel := context.WithCancel(context.Background())
		w.stopCheck = cancel
		w.caption = "画面只在本机内存中处理，不会保存或传输。"
		w.stage(checking)
		setFocus.Call(w.items[cancelCheck])
		go func() { defer cancel(); Ended(w.cb.Check(ctx)) }()
	case w.state == checking && id == cancelCheck:
		w.cancel()
	case w.state == idle && id == pasteInviteBtn:
		text := strings.TrimSpace(readClip(w.hwnd))
		if addr, pin, ok := strings.Cut(text, "#"); ok && addr != "" && pin != "" {
			setWindowText.Call(w.items[remoteAddrEdit], uintptr(unsafe.Pointer(wide(strings.TrimSpace(addr)))))
			setWindowText.Call(w.items[remotePinEdit], uintptr(unsafe.Pointer(wide(strings.TrimSpace(pin)))))
			w.caption = "已粘贴完整邀请，点击“发起连接”即可连接对方。"
		} else {
			w.caption = "剪贴板中没有可用的完整邀请，请在对方点击“复制完整邀请”。"
		}
		w.refresh()
	case w.state == idle && id == connectTrustedBtn:
		pos, _, _ := sendMessage.Call(w.items[trustedList], 0x147, 0, 0)
		if pos >= uintptr(len(w.trusted)) || w.cb.ConnectTrusted == nil {
			return
		}
		peer := w.trusted[pos]
		if err := w.cb.ConnectTrusted(peer); err != nil {
			w.caption = err.Error()
		} else {
			w.caption = "正在打开远程控制画面（免码直连 " + peer.Name + "）…"
		}
		w.refresh()
	case w.state == idle && id == connectNewBtn:
		if w.cb.ConnectInvite == nil {
			return
		}
		addr := strings.TrimSpace(getControlText(w.items[remoteAddrEdit]))
		pin := strings.TrimSpace(getControlText(w.items[remotePinEdit]))
		v, _, _ := sendMessage.Call(w.items[mutualTrustCheck], 0xf0, 0, 0)
		if err := w.cb.ConnectInvite(addr, pin, v == 1); err != nil {
			w.caption = err.Error()
		} else {
			w.caption = "正在发起连接，请在对方设备核对确认码…"
		}
		w.refresh()
	case w.state == idle && id == revokeTrust:
		pos, _, _ := sendMessage.Call(w.items[trustedList], 0x147, 0, 0)
		if pos >= uintptr(len(w.trusted)) || w.cb.Revoke == nil {
			return
		}
		peer := w.trusted[pos]
		if err := w.cb.Revoke(peer.PubKey); err != nil {
			w.caption = "撤销失败：" + err.Error()
		} else {
			w.caption = "已撤销对 " + peer.Name + " 的信任，下次连接需重新输入控制码。"
		}
		w.reloadTrusted()
		w.refresh()
	case w.state == idle && id == begin:
		w.bindSelected()
		invitation, err := w.cb.OpenInvite()
		if err != nil {
			w.caption = "无法生成控制码，请检查网络和端口。" + err.Error()
			w.refresh()
			return
		}
		w.invite = invitation
		w.inviteExpires = time.Now().Add(5 * time.Minute)
		w.caption = "控制码 5 分钟有效。首次核验双向信任后，以后无需再输控制码。"
		w.stage(waiting)
		setFocus.Call(w.items[copyCode])
	case w.state == waiting && id == copyCode:
		if clip(w.hwnd, w.invite) {
			w.caption = "已复制完整邀请。在对方设备上粘贴即可连接。"
		} else {
			w.caption = "无法复制。请手动输入地址和下方控制码。"
		}
		w.refresh()
	case w.state == asking && w.current != nil && id == reject:
		w.current.resolve(grant{})
		w.current = nil
		w.reset("已拒绝本次连接请求。")
	case id == finish:
		w.cancel()
	case w.state == asking && w.current != nil && id == accept:
		checked := func(id int) bool { v, _, _ := sendMessage.Call(w.items[id], 0xf0, 0, 0); return v == 1 }
		w.current.resolve(grant{
			input: checked(shareInput),
			audio: checked(shareAudio),
			trust: w.current.requestTrust && checked(shareTrust),
			ok:    true,
		})
		w.current = nil
		w.caption = "正在建立加密连接…"
		w.enterStreaming()
	}
}

func (w *window) enterStreaming() {
	if !w.hotkey {
		if n, _, _ := registerHotkey.Call(w.hwnd, 1, 0x4003, 0x79); n != 0 {
			w.hotkey = true
		}
	}
	w.stage(streaming)
	setFocus.Call(w.items[finish])
}

func (w *window) poll() {
	if w.current != nil && !time.Now().Before(w.current.expires) {
		w.cancel()
	}
	if w.state == waiting && !w.inviteExpires.IsZero() && time.Now().After(w.inviteExpires) {
		if w.cb.CloseInvite != nil {
			w.cb.CloseInvite()
		}
		w.reset("配对控制码已过期。已信任设备仍可直接免码连接。")
	}
	for n := 0; n < 32; n++ {
		select {
		case v := <-notices:
			switch x := v.(type) {
			case *request:
				if w.state != waiting || time.Now().After(x.expires) {
					x.resolve(grant{})
					continue
				}
				w.current = x
				w.invite = ""
				sendMessage.Call(w.items[shareInput], 0xf1, 1, 0)
				sendMessage.Call(w.items[shareAudio], 0xf1, 1, 0)
				if x.requestTrust {
					sendMessage.Call(w.items[shareTrust], 0xf1, 1, 0)
					enableWindow.Call(w.items[shareTrust], 1)
				} else {
					sendMessage.Call(w.items[shareTrust], 0xf1, 0, 0)
					enableWindow.Call(w.items[shareTrust], 0)
				}
				w.stage(asking)
				showWindow.Call(w.hwnd, 9)
				user32.NewProc("FlashWindow").Call(w.hwnd, 1)
				setFocus.Call(w.items[accept])
			case connected:
				w.caption = string(x)
				if w.state != streaming {
					w.enterStreaming()
				} else {
					w.refresh()
				}
			case progress:
				if w.state == streaming {
					w.details = string(x)
					w.refresh()
				}
			case trustUpdated:
				w.reloadTrusted()
				if w.state == idle {
					w.refresh()
				}
			case ended:
				w.reset(string(x))
				if w.closing {
					destroyWindow.Call(w.hwnd)
					return
				}
			}
		default:
			return
		}
	}
}

func (w *window) paint(hwnd uintptr) {
	var ps paintStruct
	dc, _, _ := beginPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
	defer endPaint.Call(hwnd, uintptr(unsafe.Pointer(&ps)))
	setBkMode.Call(dc, 1)

	// Left dark sidebar (symmetric with Mac)
	w.fill(dc, w.sidebarBg, 0, 0, sideW, height)
	w.fill(dc, w.brand, 24, 34, 6, 28)
	w.label(dc, w.title, 0xffffff, 40, 26, 150, 38, "帧桥")
	w.label(dc, w.small, 0xd0c4b8, 40, 60, 150, 22, "FrameDesk")
	w.fill(dc, w.brand, 18, 108, sideW-36, 38)
	w.label(dc, w.body, 0xffffff, 32, 114, 150, 26, "连接设备 · 互控")
	w.label(dc, w.small, 0xc8beb5, 24, 168, sideW-40, 24, fmt.Sprintf("已信任设备：%d 台", len(w.trusted)))
	w.label(dc, w.small, 0xa89f96, 24, 198, sideW-40, 24, "局域网双向互控")
	w.label(dc, w.small, 0xa89f96, 24, 224, sideW-40, 24, "多屏归拢 · 隐私黑幕")
	w.label(dc, w.small, 0xa89f96, 24, 250, sideW-40, 24, "急停：Ctrl+Alt+F10")
	w.label(dc, w.body, 0xffffff, 24, height-76, sideW-40, 24, w.cb.DeviceName)
	w.label(dc, w.small, 0xb8afa6, 24, height-50, sideW-40, 22, "ID "+w.cb.DeviceID)

	// Right light workspace
	w.fill(dc, w.white, sideW, 0, width-sideW, height)
	rx := sideW + 36
	rw := width - rx - 36
	sub := func(y int, msg string) { w.label(dc, w.body, ink, rx+18, y, rw-36, 28, msg) }
	code := func(y int, msg string) { w.label(dc, w.code, accent, rx+18, y, rw-36, 44, msg) }

	w.label(dc, w.title, ink, rx, 24, rw-150, 38, "帧桥互控工作台")
	w.label(dc, w.small, muted, rx, 62, rw, 22, "本机可生成控制码供对方控制，也可直接连接对方设备（Mac ↔ Windows 双端对等）。")

	switch w.state {
	case idle:
		// Card 1: Local Host
		w.fill(dc, w.panel, rx, 94, rw, 102)
		sub(102, "允许控制本机（本机地址 · 自动等待已信任设备直连）")
		w.label(dc, w.small, muted, rx+18, 170, rw-36, 22, "连接本机时自动归拢多屏、适配分辨率并开启隐私黑幕，断开自动还原。")

		// Card 2: Trusted Devices
		w.fill(dc, w.panel, rx, 212, rw, 94)
		sub(222, fmt.Sprintf("已信任设备（%d 台 · 免码直连）", len(w.trusted)))

		// Card 3: Pair New Device
		w.fill(dc, w.panel, rx, 322, rw, 214)
		sub(334, "连接新设备（输入对方地址与 20 位控制码）")
		w.label(dc, w.small, muted, rx+18, 372, 250, 20, "对方局域网地址（例如 192.168.1.20）")
		w.label(dc, w.small, muted, rx+294, 372, 280, 20, "对方 20 位控制码")

	case waiting:
		w.fill(dc, w.panel, rx, 104, rw, 210)
		sub(118, "本机配对控制码（5 分钟有效 · 首次核验后永久免码）")
		addr, pin := shortInvite(w.invite)
		w.label(dc, w.body, ink, rx+18, 148, rw-36, 26, "主机地址      "+addr)
		code(176, pin)

	case asking:
		w.fill(dc, w.panel, rx, 104, rw, 240)
		if w.current != nil {
			sub(116, fmt.Sprintf("收到来自 %s (%s) 的控制请求", w.current.peerName, w.current.peer))
			w.label(dc, w.small, muted, rx+18, 146, rw-36, 22, "请核对对方屏幕上的 4 组确认码，完全一致后再批准：")
			code(172, w.current.digits)
			w.label(dc, w.small, muted, rx+18, 220, rw-36, 22, "设备指纹 "+w.current.peerID)
			w.caption = "若非本人发起，请拒绝。45 秒后自动拒绝。"
		}

	case streaming:
		w.fill(dc, w.panel, rx, 104, rw, 210)
		w.label(dc, w.body, red, rx+18, 120, rw-36, 28, "正在共享此电脑的主屏幕（单向独占中）")
		w.label(dc, w.title, accent, rx+18, 162, rw-36, 38, w.caption)
		sub(214, w.details)
		w.label(dc, w.small, muted, rx+18, 256, rw-36, 24, "若要反向控制对方，请先点下方“断开当前共享”。")

	case stopping:
		w.fill(dc, w.panel, rx, 104, rw, 174)
		sub(174, "正在停止共享、恢复多屏布局并释放键鼠…")

	case checking:
		w.fill(dc, w.panel, rx, 104, rw, 190)
		sub(124, "本机画面自检 · 正在测试主屏幕采集与 H.264 编码…")
		w.label(dc, w.small, muted, rx+18, 164, rw-36, 24, "目标 1080p · 60 fps · 20 Mbps，请移动鼠标或拖动窗口。")
	}

	note := w.caption
	if w.state == streaming {
		if w.hotkey {
			note = "按 Ctrl + Alt + F10 随时立即亮屏并断开当前共享。"
		} else {
			note = "点击“断开当前共享”随时恢复亮屏并结束会话。"
		}
	}
	if w.state != stopping {
		w.label(dc, w.small, muted, rx, height-54, rw, 34, note)
	}
}

func (w *window) proc(hwnd uintptr, id uint32, wp, lp uintptr) uintptr {
	switch id {
	case 0xf:
		w.paint(hwnd)
	case 0x14:
		return 1
	case 0x111:
		code := wp >> 16
		ctrlID := int(wp & 0xffff)
		if ctrlID == address && code == 1 && w.state == idle {
			w.bindSelected()
		} else if code == 0 && lp != 0 && lp == w.items[ctrlID] {
			w.command(ctrlID)
		}
	case 0x135, 0x138:
		setBkMode.Call(wp, 1)
		return w.panel
	case 0x113:
		w.poll()
	case 0x312:
		w.cancel()
	case 0x10:
		if w.state == idle || w.state == waiting {
			destroyWindow.Call(hwnd)
		} else {
			w.closing = true
			w.cancel()
		}
	case 0x2:
		postQuit.Call(0)
	default:
		ret, _, _ := defWindowProc.Call(hwnd, uintptr(id), wp, lp)
		return ret
	}
	return 0
}
