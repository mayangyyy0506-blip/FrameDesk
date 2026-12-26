//go:build windows && amd64

package desk

import (
	"context"
	"errors"
	"fmt"
	"runtime"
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
	width     = 580
	height    = 536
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
	revokeTrust
)

type Callbacks struct {
	DeviceName  string
	DeviceID    string
	Addresses   []string
	Bind        func(ip string) error
	OpenInvite  func() (string, error)
	CloseInvite func()
	StopSession func()
	Shutdown    func()
	Check       func(context.Context) string
	ListTrusted func() []trust.Peer
	Revoke      func(pubKey string) error
}

type window struct {
	instance, hwnd, white, panel, brand, danger, body, small, title, code uintptr
	resources                                                             []uintptr
	items                                                                 map[int]uintptr
	dpi, state                                                            int
	cb                                                                    Callbacks
	stopCheck                                                             context.CancelFunc
	invite, caption, details, ip                                          string
	inviteExpires                                                         time.Time
	trusted                                                               []trust.Peer
	current                                                               *request
	closing, hotkey                                                       bool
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
	hwnd, _, err := createWindow.Call(0, uintptr(unsafe.Pointer(wide("FrameDeskHost"))), uintptr(unsafe.Pointer(wide("帧桥  ·  FrameDesk    工作站"))), style,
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
	add := func(id int, label string, x, y, dx, dy int, extra uintptr) {
		class := "BUTTON"
		if id == address || id == trustedList {
			class = "COMBOBOX"
		}
		h, _, _ := createWindow.Call(0, uintptr(unsafe.Pointer(wide(class))), uintptr(unsafe.Pointer(wide(label))),
			0x40010000|extra, w.px(x), w.px(y), w.px(dx), w.px(dy), w.hwnd, uintptr(id), w.instance, 0)
		w.items[id] = h
		sendMessage.Call(h, 0x30, w.body, 0)
	}
	add(address, "", 52, 166, 476, 220, 0x200003)
	for _, addr := range w.cb.Addresses {
		sendMessage.Call(w.items[address], 0x143, 0, uintptr(unsafe.Pointer(wide(addr))))
	}
	sendMessage.Call(w.items[address], 0x14e, 0, 0)

	add(trustedList, "", 52, 330, 344, 220, 0x200003)
	add(revokeTrust, "撤销信任", 408, 326, 120, 34, 0)

	add(begin, "生成配对控制码", 358, 452, 190, 44, 1)
	add(copyCode, "复制完整邀请", 32, 452, 172, 44, 0)
	add(shareInput, "允许键盘与鼠标", 52, 232, 220, 28, 3)
	add(shareAudio, "共享系统声音", 292, 232, 220, 28, 3)
	add(shareTrust, "双向信任此设备（下次免输控制码）", 52, 270, 460, 28, 3)
	add(reject, "拒绝", 32, 452, 126, 44, 0)
	add(accept, "核对一致，开始共享", 330, 452, 218, 44, 0)
	add(finish, "停止共享", 358, 452, 190, 44, 0)
	add(diagnose, "本机画面自检", 32, 452, 172, 44, 0)
	add(cancelCheck, "停止自检", 358, 452, 190, 44, 0)
	for _, h := range w.items {
		if h == 0 {
			return false
		}
	}
	return true
}

func (w *window) reloadTrusted() {
	sendMessage.Call(w.items[trustedList], 0x14b, 0, 0) // CB_RESETCONTENT
	if w.cb.ListTrusted == nil {
		w.trusted = nil
	} else {
		w.trusted = w.cb.ListTrusted()
	}
	if len(w.trusted) == 0 {
		sendMessage.Call(w.items[trustedList], 0x143, 0, uintptr(unsafe.Pointer(wide("暂无已信任设备"))))
		sendMessage.Call(w.items[trustedList], 0x14e, 0, 0)
		enableWindow.Call(w.items[trustedList], 0)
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
	w.reset("已就绪：已信任设备可直接免码连接；新设备请点击“生成配对控制码”。")
}

func (w *window) refresh() { invalidate.Call(w.hwnd, 0, 0) }
func (w *window) stage(state int) {
	w.state = state
	for id, h := range w.items {
		visible := state == idle && (id == begin || id == address || id == diagnose || id == trustedList || id == revokeTrust) ||
			state == checking && id == cancelCheck ||
			state == waiting && id == copyCode ||
			state == asking && (id == reject || id == accept || id == shareAudio || id == shareInput || id == shareTrust) ||
			(state == waiting || state == streaming) && id == finish
		if visible {
			showWindow.Call(h, 5)
		} else {
			showWindow.Call(h, 0)
		}
	}
	if state == waiting {
		setWindowText.Call(w.items[finish], uintptr(unsafe.Pointer(wide("关闭控制码"))))
	} else if state == streaming {
		setWindowText.Call(w.items[finish], uintptr(unsafe.Pointer(wide("断开当前连接"))))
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
		w.reset("已关闭配对控制码。已信任设备仍可随时直连。")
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
			w.caption = "已复制完整邀请。在 Mac 上粘贴后发起连接。"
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
	w.fill(dc, w.white, 0, 0, width, height)
	w.fill(dc, w.brand, 32, 26, 6, 29)
	w.label(dc, w.title, ink, 50, 18, 370, 46, "帧桥    FrameDesk")
	w.label(dc, w.small, muted, 396, 25, 152, 28, "本机 ID "+w.cb.DeviceID)
	sub := func(y int, msg string) { w.label(dc, w.body, ink, 52, y, 476, 30, msg) }
	code := func(y int, msg string) { w.label(dc, w.code, accent, 52, y, 476, 44, msg) }

	switch w.state {
	case idle:
		w.fill(dc, w.panel, 32, 102, 516, 152)
		w.fill(dc, w.panel, 32, 272, 516, 110)
		w.label(dc, w.body, muted, 32, 64, 516, 28, w.cb.DeviceName+"  ·  已信任设备可免码直连")
		sub(122, "本机局域网地址（持续等待已信任设备连接）")
		w.label(dc, w.small, muted, 52, 212, 476, 28, "首次配对新设备请点击下方“生成配对控制码”，未信任设备默认拒绝。")
		sub(288, fmt.Sprintf("已信任设备（%d 台）", len(w.trusted)))
	case waiting:
		w.fill(dc, w.panel, 32, 108, 516, 200)
		w.label(dc, w.body, muted, 32, 65, 516, 28, "等待新设备输入配对控制码（已信任设备仍可直接连入）")
		addr, pin := shortInvite(w.invite)
		sub(126, "主机地址      "+addr)
		code(166, pin)
		sub(228, "在 Mac 中粘贴完整邀请，或手动输入地址和 20 位控制码。")
	case asking:
		w.fill(dc, w.panel, 32, 108, 516, 214)
		if w.current != nil {
			w.label(dc, w.body, ink, 32, 65, 516, 28, fmt.Sprintf("收到来自 %s (%s) 的配对请求", w.current.peerName, w.current.peer))
			sub(118, "请核对 Mac 上的确认码，完全一致后再批准共享。")
			code(154, w.current.digits)
			w.label(dc, w.small, muted, 52, 198, 476, 24, "设备指纹 "+w.current.peerID+"  ·  勾选双向信任后，下次无需再输控制码。")
			w.caption = "若非本人发起，请拒绝。45 秒后自动拒绝。"
		}
	case streaming:
		w.fill(dc, w.panel, 32, 108, 516, 184)
		w.label(dc, w.body, red, 32, 65, 516, 28, "正在共享此电脑的主屏幕")
		sub(129, "当前会话")
		w.label(dc, w.title, accent, 52, 165, 476, 40, w.caption)
		sub(225, w.details)
	case stopping:
		w.fill(dc, w.panel, 32, 108, 516, 174)
		sub(174, "正在停止共享并释放键鼠…")
	case checking:
		w.fill(dc, w.panel, 32, 108, 516, 174)
		w.label(dc, w.body, muted, 32, 65, 516, 28, "本机画面自检")
		sub(136, "正在测试主屏幕采集与 H.264 编码…")
		sub(178, "目标 1080p · 60 fps · 20 Mbps")
		sub(220, "请移动鼠标或拖动窗口，静止桌面会降低发送帧率。")
	}
	note := w.caption
	if w.state == streaming {
		note = "点击“断开当前连接”即可结束并返回就绪状态。"
		if w.hotkey {
			note = "按 Ctrl + Alt + F10 随时断开当前连接。"
		} else {
			note = "急停快捷键不可用，请使用“断开当前连接”按钮。"
		}
	}
	if w.state != stopping {
		w.label(dc, w.small, muted, 32, 398, 516, 38, note)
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
		if ctrlID == address && code == 1 && w.state == idle { // CBN_SELCHANGE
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
