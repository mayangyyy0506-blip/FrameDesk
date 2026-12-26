//go:build windows && amd64

package client

import (
	"context"
	"fmt"
	"runtime"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"framedesk/internal/link"
	"framedesk/internal/trust"
	"framedesk/media"
	"golang.org/x/sys/windows"
)

var (
	user32             = windows.NewLazySystemDLL("user32.dll")
	kernel32           = windows.NewLazySystemDLL("kernel32.dll")
	gdi32              = windows.NewLazySystemDLL("gdi32.dll")
	getModuleHandleW   = kernel32.NewProc("GetModuleHandleW")
	registerClassW     = user32.NewProc("RegisterClassW")
	createWindowExW    = user32.NewProc("CreateWindowExW")
	destroyWindowW     = user32.NewProc("DestroyWindow")
	showWindowW        = user32.NewProc("ShowWindow")
	setWindowPosW      = user32.NewProc("SetWindowPos")
	setWindowLongPtrW  = user32.NewProc("SetWindowLongPtrW")
	getWindowLongPtrW  = user32.NewProc("GetWindowLongPtrW")
	getClientRectW     = user32.NewProc("GetClientRect")
	getWindowRectW     = user32.NewProc("GetWindowRect")
	monitorFromWindowW = user32.NewProc("MonitorFromWindow")
	getMonitorInfoW    = user32.NewProc("GetMonitorInfoW")
	defWindowProcW     = user32.NewProc("DefWindowProcW")
	getMessageW        = user32.NewProc("GetMessageW")
	translateMessageW  = user32.NewProc("TranslateMessage")
	dispatchMessageW   = user32.NewProc("DispatchMessageW")
	postMessageW       = user32.NewProc("PostMessageW")
	postQuitMessageW   = user32.NewProc("PostQuitMessage")
	setTimerW          = user32.NewProc("SetTimer")
	invalidateRectW    = user32.NewProc("InvalidateRect")
	beginPaintW        = user32.NewProc("BeginPaint")
	endPaintW          = user32.NewProc("EndPaint")
	fillRectW          = user32.NewProc("FillRect")
	drawTextW          = user32.NewProc("DrawTextW")
	setWindowTextW     = user32.NewProc("SetWindowTextW")
	sendMessageW       = user32.NewProc("SendMessageW")
	loadCursorW        = user32.NewProc("LoadCursorW")
	getAsyncKeyStateW  = user32.NewProc("GetAsyncKeyState")
	createSolidBrushW  = gdi32.NewProc("CreateSolidBrush")
	createFontW        = gdi32.NewProc("CreateFontW")
	selectObjectW      = gdi32.NewProc("SelectObject")
	deleteObjectW      = gdi32.NewProc("DeleteObject")
	setBkModeW         = gdi32.NewProc("SetBkMode")
	setTextColorW      = gdi32.NewProc("SetTextColor")
)

const (
	wmViewerStatus = 0x8010
	wmViewerLive   = 0x8011
	wmViewerEnd    = 0x8012
	btnPause       = 301
	btnFill        = 302
	btnFull        = 303
	btnDisconnect  = 304
)

type vRect struct{ left, top, right, bottom int32 }
type vMonitorInfo struct {
	cbSize  uint32
	monitor vRect
	work    vRect
	flags   uint32
}
type vWndClass struct {
	style                       uint32
	callback                    uintptr
	classExtra, windowExtra     int32
	module, icon, cursor, brush uintptr
	menu, name                  *uint16
}
type vMsg struct {
	hwnd    uintptr
	id      uint32
	wp, lp  uintptr
	time    uint32
	x, y    int32
	private uint32
}
type vPaint struct {
	dc              uintptr
	erase           int32
	bounds          vRect
	restore, update int32
	reserved        [32]byte
}

func vWide(s string) *uint16 {
	p, _ := windows.UTF16PtrFromString(s)
	return p
}

// RunViewerWindow opens a native Win32 D3D11/MediaFoundation viewer window for
// controlling a remote Mac (or Windows) peer with immersive fullscreen and an
// auto-hiding top-center toolbar. Blocks until the session ends.
func RunViewerWindow(parent context.Context, target Target, store *trust.Store, quality link.Quality) string {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	inst, _, _ := getModuleHandleW.Call(0)
	cursor, _, _ := loadCursorW.Call(0, 32512)
	bgBrush, _, _ := createSolidBrushW.Call(0x000000)
	barBrush, _, _ := createSolidBrushW.Call(0x2b1f18)
	pillBrush, _, _ := createSolidBrushW.Call(0x707070)
	font, _, _ := createFontW.Call(uintptr(^uint32(15)+1), 0, 0, 0, 500, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Microsoft YaHei UI"))))
	defer func() {
		deleteObjectW.Call(bgBrush)
		deleteObjectW.Call(barBrush)
		deleteObjectW.Call(pillBrush)
		deleteObjectW.Call(font)
	}()

	var (
		hwnd         uintptr
		statusMu     sync.Mutex
		statusText   = "正在连接对方设备…"
		endReason    = "已断开连接"
		live         atomic.Bool
		fillMode     atomic.Bool
		fullScreen   bool
		savedStyle   uintptr
		savedRect    vRect
		barVisible   bool
		hoverSince   time.Time
		leaveSince   time.Time
		frameW       atomic.Int32
		frameH       atomic.Int32
		dragging     bool
		sess         *Session
		viewer       *media.Viewer
		viewerMu     sync.Mutex
		buttons      = map[int]uintptr{}
	)
	fillMode.Store(true)

	updateBar := func() {
		show := barVisible || !fullScreen
		var r vRect
		getClientRectW.Call(hwnd, uintptr(unsafe.Pointer(&r)))
		w := int(r.right - r.left)
		if show && live.Load() {
			setWindowPosW.Call(buttons[btnPause], 0, 16, 8, 96, 30, 0x0044)
			setWindowPosW.Call(buttons[btnFill], 0, 122, 8, 92, 30, 0x0044)
			setWindowPosW.Call(buttons[btnFull], 0, uintptr(max(224, w-218)), 8, 100, 30, 0x0044)
			setWindowPosW.Call(buttons[btnDisconnect], 0, uintptr(max(330, w-108)), 8, 92, 30, 0x0044)
			for _, h := range buttons {
				showWindowW.Call(h, 5)
			}
		} else {
			for _, h := range buttons {
				showWindowW.Call(h, 0)
			}
		}
		invalidateRectW.Call(hwnd, 0, 0)
	}

	toggleFullscreen := func(enable bool) {
		if enable == fullScreen {
			return
		}
		if enable {
			savedStyle, _, _ = getWindowLongPtrW.Call(hwnd, ^uintptr(15)) // GWL_STYLE = -16
			getWindowRectW.Call(hwnd, uintptr(unsafe.Pointer(&savedRect)))
			mon, _, _ := monitorFromWindowW.Call(hwnd, 2) // MONITOR_DEFAULTTONEAREST
			var mi vMonitorInfo
			mi.cbSize = uint32(unsafe.Sizeof(mi))
			getMonitorInfoW.Call(mon, uintptr(unsafe.Pointer(&mi)))
			setWindowLongPtrW.Call(hwnd, ^uintptr(15), 0x80000000|0x10000000) // WS_POPUP | WS_VISIBLE
			setWindowPosW.Call(hwnd, 0,
				uintptr(mi.monitor.left), uintptr(mi.monitor.top),
				uintptr(mi.monitor.right-mi.monitor.left), uintptr(mi.monitor.bottom-mi.monitor.top),
				0x0020|0x0040)
			fullScreen = true
			barVisible = false
			setWindowTextW.Call(buttons[btnFull], uintptr(unsafe.Pointer(vWide("退出全屏"))))
		} else {
			setWindowLongPtrW.Call(hwnd, ^uintptr(15), savedStyle)
			setWindowPosW.Call(hwnd, 0,
				uintptr(savedRect.left), uintptr(savedRect.top),
				uintptr(savedRect.right-savedRect.left), uintptr(savedRect.bottom-savedRect.top),
				0x0020|0x0040)
			fullScreen = false
			barVisible = true
			setWindowTextW.Call(buttons[btnFull], uintptr(unsafe.Pointer(vWide("进入全屏"))))
		}
		updateBar()
	}

	mapCoords := func(lp uintptr) (u, v float64, ok bool) {
		px := float64(int16(lp & 0xffff))
		py := float64(int16((lp >> 16) & 0xffff))
		var r vRect
		getClientRectW.Call(hwnd, uintptr(unsafe.Pointer(&r)))
		cw := float64(r.right - r.left)
		ch := float64(r.bottom - r.top)
		fw := float64(frameW.Load())
		fh := float64(frameH.Load())
		return PointerPosition(px, py, cw, ch, fw, fh, dragging, fillMode.Load())
	}

	className := vWide("FrameDeskViewerWnd")
	proc := syscall.NewCallback(func(h uintptr, id uint32, wp, lp uintptr) uintptr {
		switch id {
		case 0x0005: // WM_SIZE
			w := int(lp & 0xffff)
			ht := int((lp >> 16) & 0xffff)
			viewerMu.Lock()
			if viewer != nil {
				viewer.Resize(w, ht)
			}
			viewerMu.Unlock()
			updateBar()
		case wmViewerStatus:
			invalidateRectW.Call(h, 0, 0)
		case wmViewerLive:
			live.Store(true)
			toggleFullscreen(true)
		case wmViewerEnd:
			destroyWindowW.Call(h)
		case 0x0113: // WM_TIMER
			if fullScreen && live.Load() {
				if !barVisible && !hoverSince.IsZero() && time.Since(hoverSince) >= 350*time.Millisecond {
					barVisible = true
					hoverSince = time.Time{}
					updateBar()
				}
				if barVisible && !leaveSince.IsZero() && time.Since(leaveSince) >= 600*time.Millisecond {
					barVisible = false
					leaveSince = time.Time{}
					updateBar()
				}
			}
		case 0x0200: // WM_MOUSEMOVE
			if live.Load() {
				px := int(int16(lp & 0xffff))
				py := int(int16((lp >> 16) & 0xffff))
				var r vRect
				getClientRectW.Call(h, uintptr(unsafe.Pointer(&r)))
				mid := int(r.right-r.left) / 2
				if fullScreen {
					if py <= 14 && px >= mid-90 && px <= mid+90 {
						leaveSince = time.Time{}
						if !barVisible && hoverSince.IsZero() {
							hoverSince = time.Now()
						}
					} else {
						hoverSince = time.Time{}
						if barVisible && py > 48 && leaveSince.IsZero() {
							leaveSince = time.Now()
						}
					}
				}
				if sess != nil && !(barVisible && py <= 46) {
					if u, v, ok := mapCoords(lp); ok {
						sess.SendMove(u, v)
					}
				}
			}
		case 0x0201, 0x0202, 0x0204, 0x0205, 0x0207, 0x0208: // L/R/M down/up
			if live.Load() && sess != nil {
				down := id == 0x0201 || id == 0x0204 || id == 0x0207
				btn := 0
				if id == 0x0204 || id == 0x0205 {
					btn = 1
				} else if id == 0x0207 || id == 0x0208 {
					btn = 2
				}
				if down {
					dragging = true
				} else {
					dragging = false
				}
				u, v, ok := mapCoords(lp)
				sess.SendButton(btn, down, u, v, ok)
			}
		case 0x020A: // WM_MOUSEWHEEL
			if live.Load() && sess != nil {
				delta := int(int16((wp >> 16) & 0xffff))
				sess.SendWheel(0, delta)
			}
		case 0x020E: // WM_MOUSEHWHEEL
			if live.Load() && sess != nil {
				delta := int(int16((wp >> 16) & 0xffff))
				sess.SendWheel(delta, 0)
			}
		case 0x0100, 0x0101, 0x0104, 0x0105: // WM_KEYDOWN/UP, SYSKEYDOWN/UP
			down := id == 0x0100 || id == 0x0104
			scan := int((lp >> 16) & 0xff)
			ext := (lp>>24)&1 != 0
			// Ctrl + Alt + F toggles immersive fullscreen locally.
			if down && wp == 'F' {
				ctrl, _, _ := getAsyncKeyStateW.Call(0x11)
				alt, _, _ := getAsyncKeyStateW.Call(0x12)
				if ctrl&0x8000 != 0 && alt&0x8000 != 0 {
					toggleFullscreen(!fullScreen)
					return 0
				}
			}
			if live.Load() && sess != nil && scan > 0 {
				sess.SendKey(scan, ext, down)
			}
			return 0
		case 0x0008: // WM_KILLFOCUS
			dragging = false
			if sess != nil {
				sess.SendRelease()
			}
		case 0x0111: // WM_COMMAND
			ctrlID := int(wp & 0xffff)
			switch ctrlID {
			case btnPause:
				if sess != nil {
					next := !sess.Controlling()
					sess.SetControl(next)
					if next {
						setWindowTextW.Call(buttons[btnPause], uintptr(unsafe.Pointer(vWide("暂停控制"))))
					} else {
						setWindowTextW.Call(buttons[btnPause], uintptr(unsafe.Pointer(vWide("接管键鼠"))))
					}
				}
			case btnFill:
				next := !fillMode.Load()
				fillMode.Store(next)
				if next {
					setWindowTextW.Call(buttons[btnFill], uintptr(unsafe.Pointer(vWide("铺满无黑边"))))
				} else {
					setWindowTextW.Call(buttons[btnFill], uintptr(unsafe.Pointer(vWide("完整比例"))))
				}
			case btnFull:
				toggleFullscreen(!fullScreen)
			case btnDisconnect:
				if sess != nil {
					sess.Close("已断开连接")
				}
				destroyWindowW.Call(h)
			}
		case 0x000F: // WM_PAINT
			var ps vPaint
			dc, _, _ := beginPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
			var cr vRect
			getClientRectW.Call(h, uintptr(unsafe.Pointer(&cr)))
			if !live.Load() {
				fillRectW.Call(dc, uintptr(unsafe.Pointer(&cr)), bgBrush)
				setBkModeW.Call(dc, 1)
				setTextColorW.Call(dc, 0xffffff)
				prev, _, _ := selectObjectW.Call(dc, font)
				statusMu.Lock()
				txt := statusText
				statusMu.Unlock()
				drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide(txt))), ^uintptr(0), uintptr(unsafe.Pointer(&cr)), 0x25) // DT_CENTER|DT_VCENTER|DT_SINGLELINE
				selectObjectW.Call(dc, prev)
			} else if fullScreen && !barVisible {
				mid := (cr.right - cr.left) / 2
				pill := vRect{mid - 30, 4, mid + 30, 8}
				fillRectW.Call(dc, uintptr(unsafe.Pointer(&pill)), pillBrush)
			} else if barVisible || !fullScreen {
				barRect := vRect{0, 0, cr.right, 46}
				fillRectW.Call(dc, uintptr(unsafe.Pointer(&barRect)), barBrush)
			}
			endPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
			return 0
		case 0x0010: // WM_CLOSE
			if sess != nil {
				sess.Close("已断开连接")
			}
			destroyWindowW.Call(h)
		case 0x0002: // WM_DESTROY
			postQuitMessageW.Call(0)
		default:
			r, _, _ := defWindowProcW.Call(h, uintptr(id), wp, lp)
			return r
		}
		return 0
	})

	wc := vWndClass{
		callback: proc,
		module:   inst,
		cursor:   cursor,
		brush:    bgBrush,
		name:     className,
	}
	registerClassW.Call(uintptr(unsafe.Pointer(&wc)))

	title := fmt.Sprintf("帧桥 FrameDesk · 远程控制 %s", target.Endpoint())
	const style = 0x00CF0000 | 0x02000000 // WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN
	hwnd, _, _ = createWindowExW.Call(0, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(vWide(title))),
		style, 0x80000000, 0x80000000, 1280, 800, 0, 0, inst, 0)
	if hwnd == 0 {
		return "无法创建远程画面窗口"
	}

	addBtn := func(id int, label string) {
		b, _, _ := createWindowExW.Call(0, uintptr(unsafe.Pointer(vWide("BUTTON"))), uintptr(unsafe.Pointer(vWide(label))),
			0x40000000, 0, 0, 96, 30, hwnd, uintptr(id), inst, 0)
		sendMessageW.Call(b, 0x30, font, 0)
		buttons[id] = b
	}
	addBtn(btnPause, "暂停控制")
	addBtn(btnFill, "铺满无黑边")
	addBtn(btnFull, "退出全屏")
	addBtn(btnDisconnect, "断开连接")

	v, err := media.OpenViewer(hwnd)
	if err != nil {
		destroyWindowW.Call(hwnd)
		return err.Error()
	}
	viewer = v
	defer func() {
		viewerMu.Lock()
		if viewer != nil {
			viewer.Close()
			viewer = nil
		}
		viewerMu.Unlock()
	}()

	// Measure current monitor size to send to remote host for resolution adaptation.
	mon, _, _ := monitorFromWindowW.Call(hwnd, 2)
	var mi vMonitorInfo
	mi.cbSize = uint32(unsafe.Sizeof(mi))
	getMonitorInfoW.Call(mon, uintptr(unsafe.Pointer(&mi)))
	sw := int(mi.monitor.right - mi.monitor.left)
	sh := int(mi.monitor.bottom - mi.monitor.top)

	setTimerW.Call(hwnd, 1, 80, 0)
	showWindowW.Call(hwnd, 5)

	sess, err = Start(parent, target, store, quality, sw, sh, SessionCallbacks{
		OnDigits: func(digits string) {
			statusMu.Lock()
			if target.IsTrusted() {
				statusText = "正在通过设备公钥免码直连…"
			} else {
				statusText = "请在对方设备核对确认码并批准：  " + digits
			}
			statusMu.Unlock()
			postMessageW.Call(hwnd, wmViewerStatus, 0, 0)
		},
		OnLive: func(peerName string, canControl bool) {
			postMessageW.Call(hwnd, wmViewerLive, 0, 0)
		},
		OnFrame: func(annexB []byte) {
			viewerMu.Lock()
			defer viewerMu.Unlock()
			if viewer == nil {
				return
			}
			_, w, h, decErr := viewer.Decode(annexB, fillMode.Load())
			if decErr == nil && w > 0 && h > 0 {
				frameW.Store(int32(w))
				frameH.Store(int32(h))
			}
		},
		OnEnded: func(reason string) {
			statusMu.Lock()
			endReason = reason
			statusMu.Unlock()
			postMessageW.Call(hwnd, wmViewerEnd, 0, 0)
		},
	})
	if err != nil {
		destroyWindowW.Call(hwnd)
		return err.Error()
	}

	var m vMsg
	for {
		n, _, _ := getMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(n) <= 0 {
			break
		}
		translateMessageW.Call(uintptr(unsafe.Pointer(&m)))
		dispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	sess.Close("已断开连接")
	runtime.KeepAlive(proc)
	statusMu.Lock()
	defer statusMu.Unlock()
	return endReason
}
