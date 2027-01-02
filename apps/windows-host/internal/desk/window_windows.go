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
	accent    = 0xeb632b // COLORREF (BGR) vibrant royal blue #2b63eb
	blueDark  = 0xc7481d
	red       = 0x2626dc // COLORREF (BGR) bold crimson red #dc2626
	redDark   = 0x1c1cb9
	green     = 0x45a316
	ink       = 0x302016
	muted     = 0x7a685b
	width     = 940
	height    = 660
	sideW     = 222
	idle      = 0
	waiting   = 1
	asking    = 2
	streaming = 3
	stopping  = 4
	checking  = 5

	wmTrayIcon    = 0x8020
	trayShow          = 901
	trayExit          = 902
	trayAutoStart     = 903
	traySaveLayout    = 904
	trayRestoreLayout = 905
)

const (
	address = 100 + iota
	begin
	copyCode
	copyMobileURL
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
	autoStartCheck
)

type Callbacks struct {
	DeviceName     string
	DeviceID       string
	Addresses      []string
	StartMinimized bool
	Bind           func(ip string) error
	MobileInvite   func(string) string
	OpenInvite     func() (string, error)
	CloseInvite    func()
	StopSession    func()
	SaveLayout    func() error
	RestoreLayout func() error
	HasLayout     func() bool
	Shutdown      func()
	Check          func(context.Context) string
	ListTrusted    func() []trust.Peer
	Revoke         func(pubKey string) error
	ConnectInvite  func(addr, code string, requestTrust bool) error
	ConnectTrusted func(peer trust.Peer) error
}

type drawItemStruct struct {
	ctlType    uint32
	ctlID      uint32
	itemID     uint32
	itemAction uint32
	itemState  uint32
	hwndItem   uintptr
	hDC        uintptr
	rcItem     rect
	itemData   uintptr
}

type notifyIconDataW struct {
	cbSize           uint32
	hwnd             uintptr
	uID              uint32
	uFlags           uint32
	uCallbackMessage uint32
	hIcon            uintptr
	szTip            [128]uint16
	dwState          uint32
	dwStateMask      uint32
	szInfo           [256]uint16
	uVersion         uint32
	szInfoTitle      [64]uint16
	dwInfoFlags      uint32
	guidItem         [16]byte
	hBalloonIcon     uintptr
}

var (
	shell32           = windows.NewLazySystemDLL("shell32.dll")
	shellNotifyIconW  = shell32.NewProc("Shell_NotifyIconW")
	createPopupMenu   = user32.NewProc("CreatePopupMenu")
	appendMenuW       = user32.NewProc("AppendMenuW")
	trackPopupMenu    = user32.NewProc("TrackPopupMenu")
	destroyMenu       = user32.NewProc("DestroyMenu")
	getCursorPos      = user32.NewProc("GetCursorPos")
	setForegroundWnd  = user32.NewProc("SetForegroundWindow")
	createPen         = gdi32.NewProc("CreatePen")
	roundRect         = gdi32.NewProc("RoundRect")
)

type window struct {
	instance, hwnd, white, panel, sidebarBg, brand, danger, body, bold, small, title, code uintptr
	resources                                                                              []uintptr
	items                                                                                  map[int]uintptr
	btnColors                                                                              map[int]string // "blue", "red", "neutral"
	dpi, state                                                                             int
	cb                                                                                     Callbacks
	stopCheck                                                                              context.CancelFunc
	invite, caption, details, ip                                                           string
	inviteExpires                                                                          time.Time
	trusted                                                                                []trust.Peer
	current                                                                                *request
	closing, hotkey, trayAdded, elevated                                                   bool
}

func Run(cb Callbacks) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(done)
	w := &window{
		cb:        cb,
		items:     make(map[int]uintptr),
		btnColors: make(map[int]string),
		elevated:  IsElevated(),
	}
	w.platformInit()
	w.bold = w.font("Microsoft YaHei UI", 16, 700)
	defer func() {
		w.removeTray()
		for _, obj := range w.resources {
			deleteObject.Call(obj)
		}
	}()
	if err := w.register(); err != nil {
		return err
	}
	const style = 0xca0000 | 0x02000000
	bounds := w.rect(0, 0, width, height)
	adjustRect.Call(uintptr(unsafe.Pointer(&bounds)), style, 0, 0)
	hwnd, _, err := createWindow.Call(0, uintptr(unsafe.Pointer(wide("FrameDeskHost"))), uintptr(unsafe.Pointer(wide("璐线  ·  LuXian"))), style,
		0x80000000, 0, uintptr(bounds.right-bounds.left), uintptr(bounds.bottom-bounds.top), 0, 0, w.instance, 0)
	if hwnd == 0 {
		return err
	}
	w.hwnd = hwnd
	if !w.createControls() {
		destroyWindow.Call(hwnd)
		return errors.New("创建界面失败")
	}
	w.addTray()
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
	if cb.StartMinimized {
		showWindow.Call(hwnd, 0)
	} else {
		showWindow.Call(hwnd, 5)
	}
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

func (w *window) addTray() {
	icon, _, _ := loadIcon.Call(w.instance, 1)
	if icon == 0 {
		icon, _, _ = loadIcon.Call(0, 32512)
	}
	var nid notifyIconDataW
	nid.cbSize = uint32(unsafe.Sizeof(nid))
	nid.hwnd = w.hwnd
	nid.uID = 1
	nid.uFlags = 0x01 | 0x02 | 0x04 // NIF_MESSAGE | NIF_ICON | NIF_TIP
	nid.uCallbackMessage = wmTrayIcon
	nid.hIcon = icon
	tip, _ := windows.UTF16FromString("璐线 (LuXian) · 管理员后台就绪")
	copy(nid.szTip[:], tip)
	if ok, _, _ := shellNotifyIconW.Call(0, uintptr(unsafe.Pointer(&nid))); ok != 0 {
		w.trayAdded = true
	}
}

func (w *window) removeTray() {
	if !w.trayAdded {
		return
	}
	var nid notifyIconDataW
	nid.cbSize = uint32(unsafe.Sizeof(nid))
	nid.hwnd = w.hwnd
	nid.uID = 1
	shellNotifyIconW.Call(2, uintptr(unsafe.Pointer(&nid))) // NIM_DELETE
	w.trayAdded = false
}

func (w *window) showTrayMenu() {
	menu, _, _ := createPopupMenu.Call()
	if menu == 0 {
		return
	}
	defer destroyMenu.Call(menu)
	appendMenuW.Call(menu, 0, trayShow, uintptr(unsafe.Pointer(wide("显示璐线主窗口"))))
	appendMenuW.Call(menu, 0x0800, 0, 0) // MF_SEPARATOR
	appendMenuW.Call(menu, 0, traySaveLayout, uintptr(unsafe.Pointer(wide("记住当前屏幕布局"))))
	restoreLabel := "恢复已记住的屏幕布局"
	restoreFlags := uintptr(0)
	if w.cb.HasLayout != nil && !w.cb.HasLayout() {
		restoreLabel = "恢复已记住的屏幕布局（尚未记录）"
		restoreFlags = 0x0001 // MF_GRAYED
	}
	appendMenuW.Call(menu, restoreFlags, trayRestoreLayout, uintptr(unsafe.Pointer(wide(restoreLabel))))
	appendMenuW.Call(menu, 0x0800, 0, 0) // MF_SEPARATOR
	flags := uintptr(0)
	if AutoStartEnabled() {
		flags = 0x0008 // MF_CHECKED
	}
	appendMenuW.Call(menu, flags, trayAutoStart, uintptr(unsafe.Pointer(wide("开机启动"))))
	appendMenuW.Call(menu, 0x0800, 0, 0) // MF_SEPARATOR
	appendMenuW.Call(menu, 0, trayExit, uintptr(unsafe.Pointer(wide("退出璐线"))))
	var pt struct{ x, y int32 }
	getCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	setForegroundWnd.Call(w.hwnd)
	trackPopupMenu.Call(menu, 0x0100, uintptr(pt.x), uintptr(pt.y), 0, w.hwnd, 0)
}

func (w *window) createControls() bool {
	add := func(id int, class, label string, x, y, dx, dy int, extra uintptr) {
		h, _, _ := createWindow.Call(0, uintptr(unsafe.Pointer(wide(class))), uintptr(unsafe.Pointer(wide(label))),
			0x40010000|extra, w.px(x), w.px(y), w.px(dx), w.px(dy), w.hwnd, uintptr(id), w.instance, 0)
		w.items[id] = h
		sendMessage.Call(h, 0x30, w.body, 0)
	}
	addColoredBtn := func(id int, label string, x, y, dx, dy int, theme string) {
		w.btnColors[id] = theme
		add(id, "BUTTON", label, x, y, dx, dy, 0x0B) // BS_OWNERDRAW
	}

	rx := sideW + 34
	rw := width - rx - 34

	// Card 1: Local Host (be controlled) + Autostart toggle
	add(address, "COMBOBOX", "", rx+18, 128, 226, 220, 0x200003)
	for _, addr := range w.cb.Addresses {
		sendMessage.Call(w.items[address], 0x143, 0, uintptr(unsafe.Pointer(wide(addr))))
	}
	sendMessage.Call(w.items[address], 0x14e, 0, 0)
	addColoredBtn(begin, "生成本机控制码", rx+258, 122, 186, 40, "blue")
	addColoredBtn(diagnose, "画面自检", rx+456, 122, 146, 40, "neutral")
	add(autoStartCheck, "BUTTON", "开机高权限自启并常驻托盘（启用一次后，重启电脑也免每次点 UAC）", rx+18, 172, rw-36, 24, 3)
	if AutoStartEnabled() {
		sendMessage.Call(w.items[autoStartCheck], 0xf1, 1, 0)
	}

	// Card 2: Trusted devices (BIG BLUE direct-connect button)
	add(trustedList, "COMBOBOX", "", rx+18, 260, 318, 220, 0x200003)
	addColoredBtn(connectTrustedBtn, "立即免码直连", rx+348, 252, 152, 42, "blue")
	addColoredBtn(revokeTrust, "撤销信任", rx+510, 252, 92, 42, "neutral")

	// Card 3: Pair new remote device (BIG FULL-WIDTH BLUE connect button)
	addColoredBtn(pasteInviteBtn, "粘贴完整邀请", rx+466, 336, 136, 32, "neutral")
	add(remoteAddrEdit, "EDIT", "", rx+18, 400, 276, 36, 0x00800080)
	add(remotePinEdit, "EDIT", "", rx+308, 400, 294, 36, 0x00800080)
	add(mutualTrustCheck, "BUTTON", "首次核验后双向信任此设备（下次免输控制码，并允许双向互控）", rx+18, 448, rw-36, 26, 3)
	sendMessage.Call(w.items[mutualTrustCheck], 0xf1, 1, 0)
	addColoredBtn(connectNewBtn, "发起连接", rx+18, 486, rw-36, 48, "blue")

	// Waiting / Approval / Streaming controls (BIG RED END/STOP BUTTONS)
	addColoredBtn(copyCode, "复制电脑邀请", rx+18, 250, 178, 44, "blue")
	addColoredBtn(copyMobileURL, "复制手机链接", rx+208, 250, 178, 44, "neutral")
	add(shareInput, "BUTTON", "允许键盘与鼠标", rx+18, 258, 220, 28, 3)
	add(shareAudio, "BUTTON", "共享系统声音", rx+260, 258, 210, 28, 3)
	add(shareTrust, "BUTTON", "双向信任此设备（下次免输控制码）", rx+18, 296, 460, 28, 3)
	addColoredBtn(reject, "拒绝连接", rx+18, 476, 176, 48, "red")
	addColoredBtn(accept, "核对一致，开始共享", rx+350, 476, 252, 48, "blue")
	addColoredBtn(finish, "结束远程共享", rx+18, 476, rw-36, 52, "red")
	addColoredBtn(cancelCheck, "停止自检", rx+382, 476, 220, 48, "red")

	for _, h := range w.items {
		if h == 0 {
			return false
		}
	}
	return true
}

func (w *window) drawOwnerButton(dis *drawItemStruct) {
	dc := dis.hDC
	r := dis.rcItem
	theme := w.btnColors[int(dis.ctlID)]
	pressed := dis.itemState&0x01 != 0
	disabled := dis.itemState&0x04 != 0

	var bg uintptr
	var fg uintptr = 0xffffff
	switch theme {
	case "blue":
		bg = accent
		if pressed {
			bg = blueDark
		}
		if disabled {
			bg = 0xcbb8aa
		}
	case "red":
		bg = red
		if pressed {
			bg = redDark
		}
		if disabled {
			bg = 0xa8a8c8
		}
	default:
		bg = 0xede6df
		fg = ink
		if pressed {
			bg = 0xdad0c7
		}
		if disabled {
			fg = 0xa0958b
		}
	}

	br, _, _ := createBrush.Call(bg)
	pen, _, _ := createPen.Call(0, 1, bg)
	defer deleteObject.Call(br)
	defer deleteObject.Call(pen)

	fillRect.Call(dc, uintptr(unsafe.Pointer(&r)), w.panel)
	oldBr, _, _ := selectObject.Call(dc, br)
	oldPen, _, _ := selectObject.Call(dc, pen)
	roundRect.Call(dc, uintptr(r.left), uintptr(r.top), uintptr(r.right), uintptr(r.bottom), w.px(12), w.px(12))
	selectObject.Call(dc, oldPen)
	selectObject.Call(dc, oldBr)

	label := getControlText(dis.hwndItem)
	setBkMode.Call(dc, 1)
	setTextColor.Call(dc, fg)
	f := w.bold
	if theme == "neutral" {
		f = w.body
	}
	oldF, _, _ := selectObject.Call(dc, f)
	drawText.Call(dc, uintptr(unsafe.Pointer(wide(label))), ^uintptr(0), uintptr(unsafe.Pointer(&r)), 0x8825) // DT_NOPREFIX|DT_CENTER|DT_VCENTER|DT_SINGLELINE
	selectObject.Call(dc, oldF)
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
	w.reset("已就绪：点蓝色按钮立即连接，点关闭窗口将自动最小化到右下角托盘保持免 UAC 常驻。")
}

func (w *window) refresh() { invalidate.Call(w.hwnd, 0, 0) }
func (w *window) stage(state int) {
	w.state = state
	for id, h := range w.items {
		visible := state == idle && (id == begin || id == address || id == diagnose || id == autoStartCheck || id == trustedList || id == connectTrustedBtn || id == revokeTrust || id == remoteAddrEdit || id == remotePinEdit || id == pasteInviteBtn || id == mutualTrustCheck || id == connectNewBtn) ||
			state == checking && id == cancelCheck ||
			state == waiting && (id == copyCode || id == copyMobileURL || id == finish) ||
			state == asking && (id == reject || id == accept || id == shareAudio || id == shareInput || id == shareTrust) ||
			state == streaming && id == finish
		if visible {
			showWindow.Call(h, 5)
		} else {
			showWindow.Call(h, 0)
		}
	}
	if state == waiting {
		setWindowText.Call(w.items[finish], uintptr(unsafe.Pointer(wide("关闭本机控制码"))))
	} else if state == streaming {
		setWindowText.Call(w.items[finish], uintptr(unsafe.Pointer(wide("结束远程共享（立即恢复本机屏幕）"))))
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
	case id == trayShow:
		showWindow.Call(w.hwnd, 9) // SW_RESTORE
		setForegroundWnd.Call(w.hwnd)
	case id == traySaveLayout:
		if w.cb.SaveLayout != nil {
			if err := w.cb.SaveLayout(); err != nil {
				w.caption = "记住屏幕布局失败：" + err.Error()
			} else {
				w.caption = "已记住当前多显示器布局（含主屏与复制/扩展模式），随时可右键托盘一键恢复。"
			}
		}
	case id == trayRestoreLayout:
		if w.cb.RestoreLayout != nil {
			if err := w.cb.RestoreLayout(); err != nil {
				w.caption = "恢复屏幕布局失败：" + err.Error()
			} else {
				w.caption = "已一键恢复你记住的原始屏幕布局。"
			}
		}
	case id == trayAutoStart:
		want := !AutoStartEnabled()
		if err := SetAutoStart(want); err != nil {
			w.caption = err.Error()
		} else if want {
			w.caption = "已开启免 UAC 开机高权限自启：重启电脑后将自动静默就绪。"
		} else {
			w.caption = "已关闭开机高权限自启。"
		}
		if w.items[autoStartCheck] != 0 {
			if AutoStartEnabled() {
				sendMessage.Call(w.items[autoStartCheck], 0xf1, 1, 0)
			} else {
				sendMessage.Call(w.items[autoStartCheck], 0xf1, 0, 0)
			}
		}
	case id == trayExit:
		w.closing = true
		if w.state == idle || w.state == waiting {
			destroyWindow.Call(w.hwnd)
		} else {
			w.cancel()
		}
	case w.state == idle && id == autoStartCheck:
		v, _, _ := sendMessage.Call(w.items[autoStartCheck], 0xf0, 0, 0)
		want := v == 1
		if err := SetAutoStart(want); err != nil {
			w.caption = err.Error()
			if AutoStartEnabled() {
				sendMessage.Call(w.items[autoStartCheck], 0xf1, 1, 0)
			} else {
				sendMessage.Call(w.items[autoStartCheck], 0xf1, 0, 0)
			}
		} else if want {
			w.caption = "已开启免 UAC 开机高权限自启：重启电脑后将自动静默就绪，无需再点 UAC 弹窗。"
		} else {
			w.caption = "已关闭开机高权限自启。"
		}
		w.refresh()
	case w.state == idle && id == diagnose:
		answer, _ := windows.MessageBox(windows.HWND(w.hwnd), wide("将采集并编码约 4 秒主屏幕画面，仅在内存中处理。不会连接网络、保存画面、采集声音或控制键鼠。是否开始？"), wide("璐线 · 本机画面自检"), 0x124)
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
			w.caption = "已粘贴完整邀请，点击下方蓝色“发起连接”即可连接对方。"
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
			w.caption = "已复制完整邀请。在另一台电脑上粘贴即可连接。"
		} else {
			w.caption = "无法复制。请手动输入地址和下方控制码。"
		}
		w.refresh()
	case w.state == waiting && id == copyMobileURL:
		if clip(w.hwnd, w.cb.MobileInvite(w.invite)) {
			w.caption = "已复制鸿蒙手机直连网址，发到手机华为浏览器打开并点「继续访问」即可。"
		} else {
			w.caption = "无法复制手机链接，请直接使用手机扫码。"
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

	// Left dark sidebar
	w.fill(dc, w.sidebarBg, 0, 0, sideW, height)
	w.fill(dc, w.brand, 24, 34, 6, 28)
	w.label(dc, w.title, 0xffffff, 40, 26, 160, 38, "璐线")
	w.label(dc, w.small, 0xd0c4b8, 40, 60, 160, 22, "LuXian")
	w.fill(dc, w.brand, 18, 108, sideW-36, 38)
	w.label(dc, w.body, 0xffffff, 32, 114, 160, 26, "连接设备 · 互控")
	w.label(dc, w.small, 0xc8beb5, 24, 168, sideW-40, 24, fmt.Sprintf("已信任设备：%d 台", len(w.trusted)))
	if w.elevated {
		w.label(dc, w.small, 0x7ee898, 24, 198, sideW-40, 24, "● 管理员权限已就绪")
		w.label(dc, w.small, 0xa89f96, 24, 224, sideW-40, 24, "支持游戏与高权限窗口")
	} else {
		w.label(dc, w.small, 0x60b4ff, 24, 198, sideW-40, 24, "● 普通权限（建议提权）")
	}
	w.label(dc, w.small, 0xa89f96, 24, 256, sideW-40, 24, "多屏归拢 · 隐私黑幕")
	w.label(dc, w.small, 0xa89f96, 24, 282, sideW-40, 24, "急停：Ctrl+Alt+F10")
	w.label(dc, w.body, 0xffffff, 24, height-76, sideW-40, 24, w.cb.DeviceName)
	w.label(dc, w.small, 0xb8afa6, 24, height-50, sideW-40, 22, "ID "+w.cb.DeviceID)

	// Right light workspace
	w.fill(dc, w.white, sideW, 0, width-sideW, height)
	rx := sideW + 34
	rw := width - rx - 34
	sub := func(y int, msg string) { w.label(dc, w.body, ink, rx+18, y, rw-36, 28, msg) }
	code := func(y int, msg string) { w.label(dc, w.code, accent, rx+18, y, rw-36, 44, msg) }

	w.label(dc, w.title, ink, rx, 22, rw-150, 38, "璐线互控工作台")
	w.label(dc, w.small, muted, rx, 60, rw, 22, "全方向高清原生适配、实时音频同步、悬浮小圆球控制（Mac ↔ Windows ↔ Windows 对等互控）。")

	switch w.state {
	case idle:
		// Card 1: Local Host
		w.fill(dc, w.panel, rx, 90, rw, 118)
		sub(96, "允许控制本机（本机地址 · 自动等待已信任设备直连）")

		// Card 2: Trusted Devices
		w.fill(dc, w.panel, rx, 220, rw, 90)
		sub(226, fmt.Sprintf("已信任设备（%d 台 · 免码直连）", len(w.trusted)))

		// Card 3: Pair New Device
		w.fill(dc, w.panel, rx, 322, rw, 228)
		sub(336, "连接新设备（输入对方地址与 20 位控制码）")
		w.label(dc, w.small, muted, rx+18, 376, 260, 20, "对方局域网地址（例如 192.168.1.20）")
		w.label(dc, w.small, muted, rx+308, 376, 280, 20, "对方 20 位控制码")

	case waiting:
		w.fill(dc, w.panel, rx, 104, rw, 336)
		sub(118, "本机配对控制码（5 分钟有效 · 手机扫码或电脑输入）")
		addr, pin := shortInvite(w.invite)
		w.label(dc, w.body, ink, rx+18, 152, 370, 26, "主机地址    "+addr)
		w.label(dc, w.code, accent, rx+18, 184, 380, 44, pin)
		w.label(dc, w.small, muted, rx+18, 312, 378, 56, "鸿蒙手机（华为 Pura Max 等）直接扫描右侧二维码，在华为浏览器点「继续访问」→「添加到桌面」即可全屏直控。")
		w.label(dc, w.small, accent, rx+18, 378, 378, 40, "手机地址：https://"+addr+"/mobile")
		w.paintQR(dc, qrInvite(w.cb.MobileInvite(w.invite)), rx+418, 146, 200)
		w.label(dc, w.small, muted, rx+418, 354, 200, 24, "鸿蒙手机扫码直连")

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
		w.label(dc, w.bold, red, rx+18, 120, rw-36, 28, "正在共享此电脑的主屏幕（单向独占中）")
		w.label(dc, w.title, accent, rx+18, 162, rw-36, 38, w.caption)
		sub(214, w.details)
		w.label(dc, w.small, muted, rx+18, 256, rw-36, 24, "点击下方大红按钮或按 Ctrl+Alt+F10 立即结束远程并还原多屏。")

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
			note = "点击上方大红按钮随时恢复亮屏并结束会话。"
		}
	}
	if w.state != stopping {
		w.label(dc, w.small, muted, rx, height-58, rw, 28, note)
	}
	versionRect := w.rect(rx, height-30, rw, 22)
	prevFont, _, _ := selectObject.Call(dc, w.small)
	setTextColor.Call(dc, muted)
	drawText.Call(dc, uintptr(unsafe.Pointer(wide("v0.1.0-alpha.40"))), ^uintptr(0), uintptr(unsafe.Pointer(&versionRect)), 0x8826) // right-aligned
	selectObject.Call(dc, prevFont)
}

func (w *window) proc(hwnd uintptr, id uint32, wp, lp uintptr) uintptr {
	switch id {
	case 0xf:
		w.paint(hwnd)
	case 0x14:
		return 1
	case 0x2B: // WM_DRAWITEM
		if lp != 0 {
			var dis drawItemStruct
			windows.NewLazySystemDLL("ntdll.dll").NewProc("RtlMoveMemory").Call(uintptr(unsafe.Pointer(&dis)), lp, unsafe.Sizeof(dis))
			w.drawOwnerButton(&dis)
			return 1
		}
	case wmTrayIcon:
		switch lp {
		case 0x0203, 0x0202: // WM_LBUTTONDBLCLK / WM_LBUTTONUP
			showWindow.Call(w.hwnd, 9)
			setForegroundWnd.Call(w.hwnd)
		case 0x0205: // WM_RBUTTONUP
			w.showTrayMenu()
		}
	case 0x111:
		code := wp >> 16
		ctrlID := int(wp & 0xffff)
		if ctrlID == trayShow || ctrlID == trayExit || ctrlID == trayAutoStart || ctrlID == traySaveLayout || ctrlID == trayRestoreLayout {
			w.command(ctrlID)
		} else if ctrlID == address && code == 1 && w.state == idle {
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
	case 0x10: // WM_CLOSE: always hide to system tray so host stays resident until user explicitly exits from tray!
		if w.trayAdded && !w.closing {
			showWindow.Call(hwnd, 0)
			return 0
		}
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

func (w *window) paintQR(dc uintptr, payload string, x, y, boxSize int) {
	grid := EncodeQR(payload)
	if len(grid) == 0 {
		return
	}
	n := len(grid)
	pxBox := int(w.px(boxSize))
	pxX := int(w.px(x))
	pxY := int(w.px(y))
	// White quiet zone background
	bg := rect{left: int32(pxX), top: int32(pxY), right: int32(pxX + pxBox), bottom: int32(pxY + pxBox)}
	fillRect.Call(dc, uintptr(unsafe.Pointer(&bg)), w.white)

	quiet := 2
	total := n + quiet*2
	cell := pxBox / total
	if cell < 1 {
		cell = 1
	}
	ox := pxX + (pxBox-cell*n)/2
	oy := pxY + (pxBox-cell*n)/2
	darkBrush, _, _ := createBrush.Call(0x000000)
	defer deleteObject.Call(darkBrush)
	for r := 0; r < n; r++ {
		for c := 0; c < n; c++ {
			if grid[r][c] {
				rc := rect{
					left:   int32(ox + c*cell),
					top:    int32(oy + r*cell),
					right:  int32(ox + (c+1)*cell),
					bottom: int32(oy + (r+1)*cell),
				}
				fillRect.Call(dc, uintptr(unsafe.Pointer(&rc)), darkBrush)
			}
		}
	}
}
