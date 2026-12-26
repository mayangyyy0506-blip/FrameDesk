//go:build windows && amd64

package desk

import (
	"context"
	"errors"
	"runtime"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	accent    = 0xc15b29 // COLORREF, blue
	red       = 0x3541c0
	ink       = 0x42291b
	muted     = 0x806854
	width     = 560
	height    = 444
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
	accept
	reject
	finish
	diagnose
	cancelCheck
)

type window struct {
	instance, hwnd, white, panel, brand, danger, body, small, title, code uintptr
	resources                                                             []uintptr
	items                                                                 map[int]uintptr
	dpi, state                                                            int
	addresses                                                             []string
	start                                                                 func(string) (string, error)
	stop                                                                  func()
	check                                                                 func(context.Context) string
	stopCheck                                                             context.CancelFunc
	invite, caption, details, ip                                          string
	current                                                               *request
	closing, hotkey                                                       bool
}

func Run(addresses []string, start func(string) (string, error), stop func(), check func(context.Context) string) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(done)
	w := &window{addresses: addresses, start: start, stop: stop, check: check, items: make(map[int]uintptr)}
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
		return errors.New("无法启动授权计时器")
	}
	w.reset("仅在此电脑确认后，才会开始共享主屏幕。")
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
	runtime.KeepAlive(&msg)
	return nil
}

func (w *window) createControls() bool {
	add := func(id int, label string, x, y, dx, dy int, extra uintptr) {
		class := "BUTTON"
		if id == address {
			class = "COMBOBOX"
		}
		h, _, _ := createWindow.Call(0, uintptr(unsafe.Pointer(wide(class))), uintptr(unsafe.Pointer(wide(label))),
			0x40010000|extra, w.px(x), w.px(y), w.px(dx), w.px(dy), w.hwnd, uintptr(id), w.instance, 0)
		w.items[id] = h
		sendMessage.Call(h, 0x30, w.body, 0)
	}
	add(address, "", 52, 178, 456, 230, 0x200003)
	for _, addr := range w.addresses {
		sendMessage.Call(w.items[address], 0x143, 0, uintptr(unsafe.Pointer(wide(addr))))
	}
	sendMessage.Call(w.items[address], 0x14e, 0, 0)
	add(begin, "生成一次性邀请", 338, 360, 190, 44, 1)
	add(copyCode, "复制完整邀请", 32, 360, 172, 44, 0)
	add(shareInput, "允许键盘与鼠标", 52, 235, 215, 32, 3)
	add(shareAudio, "共享系统声音", 284, 235, 210, 32, 3)
	add(reject, "拒绝", 32, 360, 126, 44, 0)
	add(accept, "核对一致，开始共享", 310, 360, 218, 44, 0)
	add(finish, "停止共享", 338, 360, 190, 44, 0)
	add(diagnose, "本机画面自检", 32, 360, 172, 44, 0)
	add(cancelCheck, "停止自检", 338, 360, 190, 44, 0)
	for _, h := range w.items {
		if h == 0 {
			return false
		}
	}
	return true
}
func (w *window) refresh() { invalidate.Call(w.hwnd, 0, 0) }
func (w *window) stage(state int) {
	w.state = state
	for id, h := range w.items {
		visible := state == idle && (id == begin || id == address || id == diagnose) || state == checking && id == cancelCheck || state == waiting && id == copyCode ||
			state == asking && (id == reject || id == accept || id == shareAudio || id == shareInput) ||
			(state == waiting || state == streaming) && id == finish
		if visible {
			showWindow.Call(h, 5)
		} else {
			showWindow.Call(h, 0)
		}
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
	w.details = ""
	w.caption = reason
	if len(w.addresses) == 0 && w.state == idle {
		w.caption = "未发现局域网地址，请连接 Wi-Fi 或网线后重新打开。"
		enableWindow.Call(w.items[begin], 0)
	}
	w.stage(idle)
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
	if w.current != nil {
		w.current.resolve(grant{})
		w.current = nil
	}
	w.stage(stopping)
	w.stop()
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
		go func() { defer cancel(); Ended(w.check(ctx)) }()
	case w.state == checking && id == cancelCheck:
		w.cancel()
	case w.state == idle && id == begin:
		pos, _, _ := sendMessage.Call(w.items[address], 0x147, 0, 0)
		if pos >= uintptr(len(w.addresses)) {
			return
		}
		w.ip = w.addresses[pos]
		invitation, err := w.start(w.ip)
		if err != nil {
			w.caption = "无法生成邀请，请检查网络和端口。" + err.Error()
			w.refresh()
			return
		}
		w.invite = invitation
		w.caption = "邀请 5 分钟有效。只发给你信任的 Mac。"
		if n, _, _ := registerHotkey.Call(w.hwnd, 1, 0x4003, 0x79); n != 0 {
			w.hotkey = true
		}
		w.stage(waiting)
		setFocus.Call(w.items[copyCode])
	case w.state == waiting && id == copyCode:
		if clip(w.hwnd, w.invite) {
			w.caption = "已复制。在 Mac 上粘贴后发起连接。"
		} else {
			w.caption = "无法复制。请手动输入地址和下方配对码。"
		}
		w.refresh()
	case w.state == asking && w.current != nil && id == reject:
		w.current.resolve(grant{})
		w.current = nil
		w.stage(stopping)
	case id == finish:
		w.cancel()
	case w.state == asking && w.current != nil && id == accept:
		checked := func(id int) bool { v, _, _ := sendMessage.Call(w.items[id], 0xf0, 0, 0); return v == 1 }
		w.current.resolve(grant{checked(shareInput), checked(shareAudio), true})
		w.current = nil
		w.caption = "正在建立加密连接…"
		w.stage(streaming)
		setFocus.Call(w.items[finish])
	}
}
func (w *window) poll() {
	if w.current != nil && !time.Now().Before(w.current.expires) {
		w.cancel()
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
				sendMessage.Call(w.items[shareInput], 0xf1, 0, 0)
				sendMessage.Call(w.items[shareAudio], 0xf1, 0, 0)
				w.stage(asking)
				showWindow.Call(w.hwnd, 9)
				user32.NewProc("FlashWindow").Call(w.hwnd, 1)
				setFocus.Call(w.items[reject])
			case connected:
				if w.state == streaming {
					w.caption = string(x)
					w.refresh()
				}
			case progress:
				if w.state == streaming {
					w.details = string(x)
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
	w.label(dc, w.small, muted, 411, 25, 122, 28, "Windows 被控端")
	w.fill(dc, w.panel, 32, 108, 496, 174)
	sub := func(y int, msg string) { w.label(dc, w.body, ink, 52, y, 456, 32, msg) }
	code := func(y int, msg string) { w.label(dc, w.code, accent, 52, y, 456, 44, msg) }
	switch w.state {
	case idle:
		w.label(dc, w.body, muted, 32, 65, 500, 28, "将这台电脑的主屏幕共享给同一局域网内的 Mac")
		sub(132, "选择这台电脑的局域网地址")
		sub(227, "只在生成邀请后等待连接，每次需要重新授权。")
	case waiting:
		w.label(dc, w.body, muted, 32, 65, 500, 28, "等待 Mac 输入邀请")
		addr, pin := shortInvite(w.invite)
		sub(124, "主机地址      "+addr)
		code(162, pin)
		sub(222, "在 Mac 中粘贴完整邀请，或手动输入地址和配对码。")
	case asking:
		if w.current != nil {
			w.label(dc, w.body, ink, 32, 65, 500, 28, "收到来自 "+w.current.peer+" 的连接请求")
			sub(118, "请核对 Mac 上的确认码，只有完全一致时才允许共享。")
			code(157, w.current.digits)
			w.label(dc, w.small, muted, 52, 201, 456, 26, "共享整个主屏幕。勾选键鼠将允许对方操作这台电脑。")
			w.caption = "若非本人发起，请拒绝。45 秒后自动拒绝。"
		}
	case streaming:
		w.label(dc, w.body, red, 32, 65, 500, 28, "正在共享此电脑的主屏幕")
		sub(129, "授权范围")
		w.label(dc, w.title, accent, 52, 165, 456, 40, w.caption)
		sub(225, w.details)
	case stopping:
		sub(174, "正在停止共享并释放键鼠…")
	case checking:
		w.label(dc, w.body, muted, 32, 65, 500, 28, "本机画面自检")
		sub(136, "正在测试主屏幕采集与 H.264 编码…")
		sub(178, "目标 1080p · 60 fps · 20 Mbps")
		sub(220, "请移动鼠标或拖动窗口，静止桌面会降低发送帧率。")
	}
	note := w.caption
	if w.state == streaming {
		note = "点击停止共享或关闭窗口即可断开。"
		if w.hotkey {
			note = "按 Ctrl + Alt + F10 随时停止共享。"
		} else {
			note = "急停快捷键不可用，请使用“停止共享”按钮。"
		}
	}
	if w.state != stopping {
		w.label(dc, w.small, muted, 32, 293, 500, 38, note)
	}
}

func (w *window) proc(hwnd uintptr, id uint32, wp, lp uintptr) uintptr {
	switch id {
	case 0xf:
		w.paint(hwnd)
	case 0x14:
		return 1
	case 0x111:
		if wp>>16 == 0 && lp != 0 && lp == w.items[int(wp&0xffff)] {
			w.command(int(wp & 0xffff))
		}
	case 0x135, 0x138:
		setBkMode.Call(wp, 1)
		return w.panel
	case 0x113:
		w.poll()
	case 0x312:
		w.cancel()
	case 0x10:
		if w.state == idle {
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
