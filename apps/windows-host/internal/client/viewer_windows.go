//go:build windows && amd64

package client

import (
	"context"
	"fmt"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"framedesk/internal/desk"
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
	screenToClientW    = user32.NewProc("ScreenToClient")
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
	loadCursorW        = user32.NewProc("LoadCursorW")
	setCursorW         = user32.NewProc("SetCursor")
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
	wmViewerMeta      = 0x8013
	wmViewerNotice    = 0x8014
	wmViewerCursor    = 0x8015
	wmViewerReconnect = 0x8016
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

// RunViewerWindow opens a native Win32 D3D11/MediaFoundation + WASAPI viewer window
// for controlling a remote Mac or Windows peer. Uses a pure video canvas paired with
// an edge-docking floating orb menu (zero D3D11 overdraw, 4ms coalesced mouse, full audio).
func RunViewerWindow(parent context.Context, target Target, store *trust.Store, requestedQuality link.Quality) string {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	inst, _, _ := getModuleHandleW.Call(0)
	cursor, _, _ := loadCursorW.Call(0, 32512)
	bgBrush, _, _ := createSolidBrushW.Call(0x160f0b)
	redBrush, _, _ := createSolidBrushW.Call(0x2626dc)
	titleFont, _, _ := createFontW.Call(uintptr(^uint32(22)+1), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Microsoft YaHei UI"))))
	codeFont, _, _ := createFontW.Call(uintptr(^uint32(30)+1), 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Consolas"))))
	bodyFont, _, _ := createFontW.Call(uintptr(^uint32(15)+1), 0, 0, 0, 500, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Microsoft YaHei UI"))))
	defer func() {
		deleteObjectW.Call(bgBrush)
		deleteObjectW.Call(redBrush)
		deleteObjectW.Call(titleFont)
		deleteObjectW.Call(codeFont)
		deleteObjectW.Call(bodyFont)
	}()

	var (
		hwnd         uintptr
		statusMu     sync.Mutex
		statusText   = "正在连接对方设备…"
		digitsText   = ""
		noticeText   = ""
		noticeUntil  time.Time
		endReason    = "已断开连接"
		live         atomic.Bool
		wasLive      atomic.Bool
		userClosed   atomic.Bool
		fillMode     atomic.Bool // default false = crisp 1:1 aspect-fit (zero stretching, zero cropping)
		fullScreen   bool
		savedStyle   uintptr
		savedRect    vRect
		frameW       atomic.Int32
		frameH       atomic.Int32
		heldButtons  = map[int]bool{}
		relativeLock bool
		centerX      int32
		centerY      int32
		ignoreWarp   bool
		pendingMove    bool
		pendingU       float64
		pendingV       float64
		lastSentU      = -1.0
		lastSentV      = -1.0
		lastMoveSent   time.Time
		pendingWheelDX int
		pendingWheelDY int
		lastWheelSent  time.Time
		cancelBtnR     vRect
		sess         *Session
		sessMu       sync.Mutex
		reconnecting atomic.Bool
		retryCount   atomic.Int32
		windowActive atomic.Bool
		viewer       *media.Viewer
		viewerMu     sync.Mutex
		audioPlayer  *media.AudioPlayer
		orb          *floatingOrb
		nativeQ      link.Quality
		activeCursor atomic.Uintptr
		lastClipSeq  uint32
		lastClipText string
		lastClipPoll time.Time
	)
	fillMode.Store(false)
	windowActive.Store(true)
	activeCursor.Store(cursor)
	lastClipSeq = desk.ClipboardSequence()

	currentSess := func() *Session {
		sessMu.Lock()
		defer sessMu.Unlock()
		return sess
	}

	var startSession func(q link.Quality) error

	anyButtonHeld := func() bool {
		for _, down := range heldButtons {
			if down {
				return true
			}
		}
		return false
	}

	releaseRelative := func() {
		if !relativeLock {
			return
		}
		relativeLock = false
		clipCursorW.Call(0)
		showCursorW.Call(1)
		if s := currentSess(); s != nil {
			s.SetRelativeCursor(false)
		}
		if orb != nil {
			orb.refresh()
		}
	}

	engageRelative := func() {
		s := currentSess()
		if s == nil || !s.Controlling() || relativeLock {
			return
		}
		var wr vRect
		getWindowRectW.Call(hwnd, uintptr(unsafe.Pointer(&wr)))
		centerX = (wr.left + wr.right) / 2
		centerY = (wr.top + wr.bottom) / 2
		clipCursorW.Call(uintptr(unsafe.Pointer(&wr)))
		showCursorW.Call(0)
		ignoreWarp = true
		setCursorPosW.Call(uintptr(centerX), uintptr(centerY))
		relativeLock = true
		s.SetRelativeCursor(true)
		if orb != nil {
			orb.refresh()
		}
	}

	flushPendingMove := func() {
		s := currentSess()
		if !pendingMove || s == nil || !live.Load() {
			return
		}
		pendingMove = false
		lastMoveSent = time.Now()
		lastSentU, lastSentV = pendingU, pendingV
		s.SendMove(pendingU, pendingV)
	}

	flushPendingWheel := func(force bool) {
		s := currentSess()
		if (pendingWheelDX == 0 && pendingWheelDY == 0) || s == nil || !live.Load() {
			if s == nil || !live.Load() {
				pendingWheelDX, pendingWheelDY = 0, 0
			}
			return
		}
		if !force && (time.Since(lastWheelSent) < 8*time.Millisecond || s.BufferedAmount() > 512) {
			return
		}
		if pendingMove {
			flushPendingMove()
		}
		dx := max(-32767, min(32767, pendingWheelDX))
		dy := max(-32767, min(32767, pendingWheelDY))
		pendingWheelDX, pendingWheelDY = 0, 0
		lastWheelSent = time.Now()
		if dx != 0 || dy != 0 {
			s.SendWheel(dx, dy)
		}
	}

	syncWheelCursor := func(lp uintptr) {
		if relativeLock {
			return
		}
		pt := vPoint{
			x: int32(int16(lp & 0xffff)),
			y: int32(int16((lp >> 16) & 0xffff)),
		}
		screenToClientW.Call(hwnd, uintptr(unsafe.Pointer(&pt)))
		var r vRect
		getClientRectW.Call(hwnd, uintptr(unsafe.Pointer(&r)))
		cw := float64(r.right - r.left)
		ch := float64(r.bottom - r.top)
		fw := float64(frameW.Load())
		fh := float64(frameH.Load())
		if u, v, ok := PointerPosition(float64(pt.x), float64(pt.y), cw, ch, fw, fh, anyButtonHeld(), fillMode.Load()); ok {
			du, dv := u-lastSentU, v-lastSentV
			if lastSentU < 0 || du*du+dv*dv > 0.0002*0.0002 {
				pendingU, pendingV = u, v
				pendingMove = true
			}
		}
	}

	toggleFullscreen := func(enable bool) {
		if enable == fullScreen {
			return
		}
		if enable {
			savedStyle, _, _ = getWindowLongPtrW.Call(hwnd, ^uintptr(15))
			getWindowRectW.Call(hwnd, uintptr(unsafe.Pointer(&savedRect)))
			mon, _, _ := monitorFromWindowW.Call(hwnd, 2)
			var mi vMonitorInfo
			mi.cbSize = uint32(unsafe.Sizeof(mi))
			getMonitorInfoW.Call(mon, uintptr(unsafe.Pointer(&mi)))
			setWindowLongPtrW.Call(hwnd, ^uintptr(15), 0x80000000|0x10000000)
			setWindowPosW.Call(hwnd, 0,
				uintptr(mi.monitor.left), uintptr(mi.monitor.top),
				uintptr(mi.monitor.right-mi.monitor.left), uintptr(mi.monitor.bottom-mi.monitor.top),
				0x0020|0x0040)
			fullScreen = true
		} else {
			setWindowLongPtrW.Call(hwnd, ^uintptr(15), savedStyle)
			setWindowPosW.Call(hwnd, 0,
				uintptr(savedRect.left), uintptr(savedRect.top),
				uintptr(savedRect.right-savedRect.left), uintptr(savedRect.bottom-savedRect.top),
				0x0020|0x0040)
			fullScreen = false
		}
		if orb != nil {
			orb.reposition()
		}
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
		return PointerPosition(px, py, cw, ch, fw, fh, anyButtonHeld(), fillMode.Load())
	}

	className := vWide("LuXianViewerWnd")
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
			if orb != nil {
				orb.reposition()
			}
			if !live.Load() {
				invalidateRectW.Call(h, 0, 0)
			}
		case 0x0003: // WM_MOVE
			if orb != nil {
				orb.reposition()
			}
		case wmViewerStatus:
			invalidateRectW.Call(h, 0, 0)
		case wmViewerLive:
			live.Store(true)
			wasLive.Store(true)
			reconnecting.Store(false)
			retryCount.Store(0)
			if !fullScreen && windowActive.Load() {
				toggleFullscreen(true)
			}
			if orb != nil && windowActive.Load() {
				orb.show(true)
			}
			if windowActive.Load() {
				setFocusW.Call(h)
			}
		case wmViewerReconnect:
			live.Store(false)
			releaseRelative()
			if orb != nil {
				orb.show(false)
			}
			invalidateRectW.Call(h, 0, 0)
		case wmViewerMeta:
			if orb != nil {
				orb.refresh()
			}
		case wmViewerNotice:
			invalidateRectW.Call(h, 0, 0)
		case wmViewerCursor:
			if c := activeCursor.Load(); c != 0 && !relativeLock {
				setCursorW.Call(c)
			}
		case 0x0006: // WM_ACTIVATE: seamless Virtual Desktop / Alt+Tab residency!
			activeNow := (wp & 0xffff) != 0
			windowActive.Store(activeNow)
			if !activeNow {
				if audioPlayer != nil {
					audioPlayer.SetBackgroundMuted(true)
				}
				if orb != nil {
					orb.show(false)
				}
				releaseRelative()
				for k := range heldButtons {
					delete(heldButtons, k)
				}
				pendingWheelDX, pendingWheelDY = 0, 0
				releaseCaptureW.Call()
				if s := currentSess(); s != nil {
					s.SendRelease()
				}
			} else {
				if audioPlayer != nil {
					audioPlayer.SetBackgroundMuted(false)
				}
				if live.Load() {
					if orb != nil {
						orb.show(true)
					}
					if s := currentSess(); s != nil {
						s.RequestKeyframe()
					}
				}
			}
		case 0x0020: // WM_SETCURSOR
			if live.Load() && !relativeLock && (lp&0xffff) == 1 { // HTCLIENT
				if c := activeCursor.Load(); c != 0 {
					setCursorW.Call(c)
					return 1
				}
			}
			r, _, _ := defWindowProcW.Call(h, uintptr(id), wp, lp)
			return r
		case wmViewerEnd:
			releaseRelative()
			if orb != nil {
				orb.show(false)
			}
			destroyWindowW.Call(h)
		case 0x0113: // WM_TIMER (4ms move / 8ms wheel flush + orb tick + 350ms clipboard sync)
			if pendingMove && time.Since(lastMoveSent) >= 4*time.Millisecond && currentSess() != nil && currentSess().BufferedAmount() <= 2048 {
				flushPendingMove()
			}
			if pendingWheelDX != 0 || pendingWheelDY != 0 {
				flushPendingWheel(false)
			}
			if live.Load() && orb != nil {
				orb.tick()
			}
			if s := currentSess(); live.Load() && s != nil && time.Since(lastClipPoll) >= 350*time.Millisecond {
				lastClipPoll = time.Now()
				if seq := desk.ClipboardSequence(); seq != 0 && seq != lastClipSeq {
					lastClipSeq = seq
					if txt := desk.ReadClipboardText(); txt != "" && txt != lastClipText {
						lastClipText = txt
						s.SendClipboard(txt)
					}
				}
			}
		case 0x0200: // WM_MOUSEMOVE
			s := currentSess()
			if !live.Load() || s == nil {
				return 0
			}
			if relativeLock {
				if ignoreWarp {
					ignoreWarp = false
					return 0
				}
				var pt vPoint
				getCursorPosW.Call(uintptr(unsafe.Pointer(&pt)))
				dx := int(pt.x - centerX)
				dy := int(pt.y - centerY)
				if dx != 0 || dy != 0 {
					s.SendRelative(dx, dy)
					ignoreWarp = true
					setCursorPosW.Call(uintptr(centerX), uintptr(centerY))
				}
				return 0
			}
			if u, v, ok := mapCoords(lp); ok {
				pendingU = u
				pendingV = v
				pendingMove = true
				if time.Since(lastMoveSent) >= 4*time.Millisecond && s.BufferedAmount() <= 2048 {
					flushPendingMove()
				}
			}
		case 0x0201, 0x0202, 0x0204, 0x0205, 0x0207, 0x0208, 0x020B, 0x020C: // L/R/M/X down/up
			if !live.Load() {
				if id == 0x0201 {
					px := int32(int16(lp & 0xffff))
					py := int32(int16((lp >> 16) & 0xffff))
					if px >= cancelBtnR.left && px <= cancelBtnR.right && py >= cancelBtnR.top && py <= cancelBtnR.bottom {
						userClosed.Store(true)
						if s := currentSess(); s != nil {
							s.Close("已取消连接")
						}
						destroyWindowW.Call(h)
					}
				}
				return 0
			}
			if orb != nil && orb.expanded {
				orb.collapse()
			}
			s := currentSess()
			if s == nil {
				return 0
			}
			down := id == 0x0201 || id == 0x0204 || id == 0x0207 || id == 0x020B
			btn := 0
			switch id {
			case 0x0204, 0x0205:
				btn = 1
			case 0x0207, 0x0208:
				btn = 2
			case 0x020B, 0x020C:
				xb := (wp >> 16) & 0xffff
				if xb == 2 {
					btn = 4
				} else {
					btn = 3
				}
			}
			flushPendingMove()
			flushPendingWheel(true)
			if down {
				if !anyButtonHeld() {
					setCaptureW.Call(h)
				}
				heldButtons[btn] = true
			} else {
				delete(heldButtons, btn)
				if !anyButtonHeld() {
					releaseCaptureW.Call()
				}
			}
			if relativeLock {
				s.SendButton(btn, down, 0, 0, false)
			} else {
				u, v, ok := mapCoords(lp)
				s.SendButton(btn, down, u, v, ok)
			}
		case 0x020A: // WM_MOUSEWHEEL
			if s := currentSess(); live.Load() && s != nil {
				syncWheelCursor(lp)
				delta := NormalizeWheelDelta(int(int16((wp >> 16) & 0xffff)))
				pendingWheelDY = max(-32767, min(32767, pendingWheelDY+delta))
				flushPendingWheel(false)
			}
		case 0x020E: // WM_MOUSEHWHEEL
			if s := currentSess(); live.Load() && s != nil {
				syncWheelCursor(lp)
				delta := NormalizeWheelDelta(int(int16((wp >> 16) & 0xffff)))
				pendingWheelDX = max(-32767, min(32767, pendingWheelDX+delta))
				flushPendingWheel(false)
			}
		case 0x0100, 0x0101, 0x0104, 0x0105: // WM_KEYDOWN/UP, SYSKEYDOWN/UP
			flushPendingWheel(true)
			down := id == 0x0100 || id == 0x0104
			scan := int((lp >> 16) & 0xff)
			ext := (lp>>24)&1 != 0
			ctrl, _, _ := getAsyncKeyStateW.Call(0x11)
			alt, _, _ := getAsyncKeyStateW.Call(0x12)
			if down && ctrl&0x8000 != 0 && alt&0x8000 != 0 {
				if wp == 'F' {
					toggleFullscreen(!fullScreen)
					return 0
				}
				if wp == 0x0D { // Ctrl+Alt+Enter releases relative mouse lock
					releaseRelative()
					return 0
				}
			}
			if s := currentSess(); live.Load() && s != nil && scan > 0 {
				s.SendKey(scan, ext, down)
			}
			return 0
		case 0x0215: // WM_CAPTURECHANGED
			if anyButtonHeld() {
				for k := range heldButtons {
					delete(heldButtons, k)
				}
				if s := currentSess(); s != nil {
					s.SendRelease()
				}
			}
		case 0x0008: // WM_KILLFOCUS
			releaseRelative()
			for k := range heldButtons {
				delete(heldButtons, k)
			}
			releaseCaptureW.Call()
			if s := currentSess(); s != nil {
				s.SendRelease()
			}
		case 0x000F: // WM_PAINT
			var ps vPaint
			dc, _, _ := beginPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
			var cr vRect
			getClientRectW.Call(h, uintptr(unsafe.Pointer(&cr)))
			if !live.Load() {
				fillRectW.Call(dc, uintptr(unsafe.Pointer(&cr)), bgBrush)
				setBkModeW.Call(dc, 1)
				cx := (cr.left + cr.right) / 2
				cy := (cr.top + cr.bottom) / 2
				statusMu.Lock()
				txt := statusText
				dig := digitsText
				statusMu.Unlock()

				prev, _, _ := selectObjectW.Call(dc, titleFont)
				setTextColorW.Call(dc, 0xffffff)
				tr := vRect{cr.left + 40, cy - 110, cr.right - 40, cy - 60}
				drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide(txt))), ^uintptr(0), uintptr(unsafe.Pointer(&tr)), 0x25)
				selectObjectW.Call(dc, prev)

				if dig != "" {
					prev, _, _ = selectObjectW.Call(dc, codeFont)
					setTextColorW.Call(dc, 0xffaa60)
					dr := vRect{cr.left + 40, cy - 48, cr.right - 40, cy + 8}
					drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide(dig))), ^uintptr(0), uintptr(unsafe.Pointer(&dr)), 0x25)
					selectObjectW.Call(dc, prev)
				}

				// Big Red "取消连接" Button
				cancelBtnR = vRect{cx - 110, cy + 44, cx + 110, cy + 92}
				pen, _, _ := createPenW.Call(0, 1, 0x2626dc)
				op, _, _ := selectObjectW.Call(dc, pen)
				ob, _, _ := selectObjectW.Call(dc, redBrush)
				roundRectW.Call(dc, uintptr(cancelBtnR.left), uintptr(cancelBtnR.top), uintptr(cancelBtnR.right), uintptr(cancelBtnR.bottom), 12, 12)
				selectObjectW.Call(dc, op)
				selectObjectW.Call(dc, ob)
				deleteObjectW.Call(pen)
				prev, _, _ = selectObjectW.Call(dc, bodyFont)
				setTextColorW.Call(dc, 0xffffff)
				drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide("取消连接"))), ^uintptr(0), uintptr(unsafe.Pointer(&cancelBtnR)), 0x25)
				selectObjectW.Call(dc, prev)
			}
			endPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
			return 0
		case 0x0010: // WM_CLOSE
			userClosed.Store(true)
			releaseRelative()
			if orb != nil {
				orb.show(false)
			}
			if s := currentSess(); s != nil {
				s.Close("已断开连接")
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

	title := fmt.Sprintf("璐线 · 远程控制 %s", target.Endpoint())
	const style = 0x00CF0000 | 0x02000000
	hwnd, _, _ = createWindowExW.Call(0, uintptr(unsafe.Pointer(className)), uintptr(unsafe.Pointer(vWide(title))),
		style, 0x80000000, 0x80000000, 1280, 800, 0, 0, inst, 0)
	if hwnd == 0 {
		return "无法创建远程画面窗口"
	}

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

	if ap, apErr := media.OpenAudioPlayer(); apErr == nil {
		audioPlayer = ap
		defer audioPlayer.Close()
	}

	// Read local monitor's native physical resolution for crisp zero-blur adaptation.
	mon, _, _ := monitorFromWindowW.Call(hwnd, 2)
	var mi vMonitorInfo
	mi.cbSize = uint32(unsafe.Sizeof(mi))
	getMonitorInfoW.Call(mon, uintptr(unsafe.Pointer(&mi)))
	sw := int(mi.monitor.right - mi.monitor.left)
	sh := int(mi.monitor.bottom - mi.monitor.top)
	nativeQ = NativeQuality(sw, sh)
	initQ := requestedQuality
	if initQ.Width == 0 || initQ.Height == 0 {
		initQ = nativeQ
	}

	orb = newFloatingOrb(inst, hwnd, orbActions{
		getState: func() orbState {
			st := orbState{
				fillMode:   fillMode.Load(),
				fullScreen: fullScreen,
				relative:   relativeLock,
				nativeQ:    nativeQ,
				volume:     1.0,
			}
			if s := currentSess(); s != nil {
				st.controlling = s.Controlling()
				st.canControl = s.CanControl()
				st.privacy = s.PrivacyActive()
				st.canHear = s.CanHear()
				st.quality = s.Quality()
				st.peerName = s.PeerName()
			}
			if audioPlayer != nil {
				st.muted = audioPlayer.Muted()
				st.volume = audioPlayer.Volume()
			}
			return st
		},
		onDisconnect: func() {
			userClosed.Store(true)
			if s := currentSess(); s != nil {
				s.Close("已断开连接")
			}
			destroyWindowW.Call(hwnd)
		},
		onToggleInput: func() {
			s := currentSess()
			if s == nil {
				return
			}
			next := !s.Controlling()
			if !next {
				releaseRelative()
			}
			s.SetControl(next)
		},
		onToggleRel: func() {
			if relativeLock {
				releaseRelative()
			} else {
				engageRelative()
			}
		},
		onToggleMute: func() {
			if audioPlayer != nil {
				audioPlayer.SetMuted(!audioPlayer.Muted())
			}
		},
		onSetVolume: func(val float32) {
			if audioPlayer != nil {
				audioPlayer.SetMuted(val <= 0.01)
				audioPlayer.SetVolume(val)
			}
		},
		onSetQuality: func(q link.Quality) {
			if s := currentSess(); s != nil {
				s.SetQuality(q)
			}
		},
		onToggleFill: func() {
			fillMode.Store(!fillMode.Load())
		},
		onTogglePriv: func() {
			if s := currentSess(); s != nil {
				s.SetPrivacy(!s.PrivacyActive())
			}
		},
		onToggleFull: func() {
			toggleFullscreen(!fullScreen)
		},
		onShortcut: func(codes ...int) {
			if s := currentSess(); s != nil {
				s.SendKeyChord(codes...)
			}
		},
		onFocusCanvas: func() {
			setForegroundWndW.Call(hwnd)
			setFocusW.Call(hwnd)
		},
	})
	defer orb.close()

	setTimerW.Call(hwnd, 1, 10, 0)
	showWindowW.Call(hwnd, 5)

	isFatalReason := func(r string) bool {
		for _, tok := range []string{"配对码", "身份验证", "取消对本机的信任", "未开启配对", "未批准", "主动停止共享", "取消连接"} {
			if strings.Contains(r, tok) {
				return true
			}
		}
		return false
	}

	startSession = func(q link.Quality) error {
		registered := make(chan struct{})
		defer close(registered)
		var cur *Session
		var err error
		cur, err = Start(parent, target, store, q, sw, sh, SessionCallbacks{
			OnDigits: func(digits string) {
				statusMu.Lock()
				if reconnecting.Load() {
					statusText = "网络波动，正在无感自动重连…"
					digitsText = ""
				} else if target.IsTrusted() {
					statusText = "正在通过设备公钥免码直连…"
					digitsText = ""
				} else {
					statusText = "请在对方设备核对以下确认码并批准"
					digitsText = digits
				}
				statusMu.Unlock()
				postMessageW.Call(hwnd, wmViewerStatus, 0, 0)
			},
			OnLive: func(peerName string, canControl bool) {
				postMessageW.Call(hwnd, wmViewerLive, 0, 0)
			},
			PresentFrame: func(annexB []byte) (bool, error) {
				<-registered
				if currentSess() != cur { return false, nil }
				viewerMu.Lock()
				defer viewerMu.Unlock()
				if viewer == nil {
					return false, nil
				}
				n, w, h, decErr := viewer.Decode(annexB, fillMode.Load())
				if decErr == nil && w > 0 && h > 0 {
					frameW.Store(int32(w))
					frameH.Store(int32(h))
				}
				return n > 0 && w > 0 && h > 0, decErr
			},
			OnAudioOpus: func(opus []byte) {
				if audioPlayer != nil {
					audioPlayer.PlayOpus(opus)
				}
			},
			OnAudioPCM: func(pcm []byte) {
				if audioPlayer != nil {
					audioPlayer.PlayPCM16(pcm)
				}
			},
			OnCursorShape: func(shape string) {
				if hCur, _, _ := loadCursorW.Call(0, desk.CursorResourceID(shape)); hCur != 0 {
					activeCursor.Store(hCur)
					postMessageW.Call(hwnd, wmViewerCursor, 0, 0)
				}
			},
			OnClipboard: func(text string) {
				statusMu.Lock()
				lastClipText = text
				statusMu.Unlock()
				desk.WriteClipboardText(text)
				lastClipSeq = desk.ClipboardSequence()
			},
			OnMetaChange: func() {
				postMessageW.Call(hwnd, wmViewerMeta, 0, 0)
			},
			OnNotice: func(text string) {
				statusMu.Lock()
				noticeText = text
				noticeUntil = time.Now().Add(4 * time.Second)
				statusMu.Unlock()
				_ = noticeText
				_ = noticeUntil
				postMessageW.Call(hwnd, wmViewerNotice, 0, 0)
			},
			OnEnded: func(reason string) {
				<-registered
				// Only handle callbacks for the active session instance.
				if currentSess() != cur {
					return
				}
				if userClosed.Load() || cur.UserClosed() || cur.PeerStopped() || isFatalReason(reason) {
					statusMu.Lock()
					endReason = reason
					statusMu.Unlock()
					postMessageW.Call(hwnd, wmViewerEnd, 0, 0)
					return
				}
				// Case 1: Initial first-click startup glitch -> seamless silent auto-retry (up to 2 times).
				if !wasLive.Load() {
					n := retryCount.Add(1)
					if n <= 2 {
						statusMu.Lock()
						statusText = fmt.Sprintf("正在自动重试建立连接（第 %d 次）…", n)
						digitsText = ""
						statusMu.Unlock()
						postMessageW.Call(hwnd, wmViewerStatus, 0, 0)
						go func(attempt int32) {
							time.Sleep(time.Duration(400*attempt) * time.Millisecond)
							if !userClosed.Load() {
								_ = startSession(q)
							}
						}(n)
						return
					}
					statusMu.Lock()
					endReason = reason
					statusMu.Unlock()
					postMessageW.Call(hwnd, wmViewerEnd, 0, 0)
					return
				}
				// Case 2: Resident trusted session experienced unexpected network blip -> silent auto-reconnect!
				if target.IsTrusted() {
					reconnecting.Store(true)
					n := retryCount.Add(1)
					delays := []time.Duration{1 * time.Second, 2 * time.Second, 4 * time.Second, 6 * time.Second}
					wait := delays[min(int(n-1), len(delays)-1)]
					statusMu.Lock()
					statusText = fmt.Sprintf("网络波动，正在无感自动重连（第 %d 次）…", n)
					digitsText = ""
					statusMu.Unlock()
					postMessageW.Call(hwnd, wmViewerReconnect, 0, 0)
					go func() {
						time.Sleep(wait)
						if !userClosed.Load() {
							_ = startSession(cur.Quality())
						}
					}()
					return
				}
				statusMu.Lock()
				endReason = reason
				statusMu.Unlock()
				postMessageW.Call(hwnd, wmViewerEnd, 0, 0)
			},
		})
		if err != nil {
			return err
		}
		sessMu.Lock()
		sess = cur
		sessMu.Unlock()
		return nil
	}

	if err = startSession(initQ); err != nil {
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
	userClosed.Store(true)
	releaseRelative()
	if s := currentSess(); s != nil {
		s.Close("已断开连接")
	}
	runtime.KeepAlive(proc)
	statusMu.Lock()
	defer statusMu.Unlock()
	return endReason
}
