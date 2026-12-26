//go:build windows && amd64

package display

import (
	"runtime"
	"sync/atomic"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32                    = windows.NewLazySystemDLL("kernel32.dll")
	gdi32                       = windows.NewLazySystemDLL("gdi32.dll")
	getModuleHandleW            = kernel32.NewProc("GetModuleHandleW")
	registerClassW              = user32.NewProc("RegisterClassW")
	createWindowExW             = user32.NewProc("CreateWindowExW")
	destroyWindowW              = user32.NewProc("DestroyWindow")
	showWindowW                 = user32.NewProc("ShowWindow")
	defWindowProcW              = user32.NewProc("DefWindowProcW")
	getMessageW                 = user32.NewProc("GetMessageW")
	translateMessageW           = user32.NewProc("TranslateMessage")
	dispatchMessageW            = user32.NewProc("DispatchMessageW")
	postMessageW                = user32.NewProc("PostMessageW")
	postQuitMessageW            = user32.NewProc("PostQuitMessage")
	setLayeredWindowAttributesW = user32.NewProc("SetLayeredWindowAttributes")
	setWindowDisplayAffinityW   = user32.NewProc("SetWindowDisplayAffinity")
	getStockObjectW             = gdi32.NewProc("GetStockObject")
)

const (
	wdaExcludeFromCapture = 0x00000011
	wmPrivacyToggle       = 0x8001 // WM_APP + 1
	wmPrivacyQuit         = 0x8002 // WM_APP + 2
)

type privacyCmd struct {
	enable bool
	reply  chan privacyReply
}

type privacyReply struct {
	active bool
	note   string
}

type privacyCurtain struct {
	ready     chan struct{}
	cmds      chan privacyCmd
	hwndVal   atomic.Uintptr
	closed    atomic.Bool
	done      chan struct{}
}

func newPrivacyCurtain() *privacyCurtain {
	p := &privacyCurtain{
		ready: make(chan struct{}),
		cmds:  make(chan privacyCmd, 4),
		done:  make(chan struct{}),
	}
	go p.loop()
	<-p.ready
	return p
}

func (p *privacyCurtain) hwnd() uintptr { return p.hwndVal.Load() }

func (p *privacyCurtain) setEnabled(enable bool) (bool, string) {
	if p.closed.Load() {
		return false, ""
	}
	hwnd := p.hwndVal.Load()
	if hwnd == 0 {
		return false, "隐私黑幕窗口初始化失败"
	}
	rep := make(chan privacyReply, 1)
	p.cmds <- privacyCmd{enable: enable, reply: rep}
	postMessageW.Call(hwnd, wmPrivacyToggle, 0, 0)
	r := <-rep
	return r.active, r.note
}

func (p *privacyCurtain) close() {
	if !p.closed.CompareAndSwap(false, true) {
		return
	}
	if hwnd := p.hwndVal.Load(); hwnd != 0 {
		postMessageW.Call(hwnd, wmPrivacyQuit, 0, 0)
	}
	<-p.done
}

type wndClassW struct {
	style                       uint32
	callback                    uintptr
	classExtra, windowExtra     int32
	module, icon, cursor, brush uintptr
	menu, name                  *uint16
}

type msgW struct {
	hwnd    uintptr
	id      uint32
	wp, lp  uintptr
	time    uint32
	x, y    int32
	private uint32
}

func (p *privacyCurtain) loop() {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(p.done)

	inst, _, _ := getModuleHandleW.Call(0)
	blackBrush, _, _ := getStockObjectW.Call(4) // BLACK_BRUSH
	className, _ := windows.UTF16PtrFromString("FrameDeskPrivacyCurtain")
	active := false

	proc := syscall.NewCallback(func(hwnd uintptr, id uint32, wp, lp uintptr) uintptr {
		switch id {
		case wmPrivacyToggle:
			for {
				select {
				case cmd := <-p.cmds:
					if !cmd.enable {
						showWindowW.Call(hwnd, 0) // SW_HIDE
						active = false
						cmd.reply <- privacyReply{active: false}
						continue
					}
					vx, _, _ := getSystemMetrics.Call(76) // SM_XVIRTUALSCREEN
					vy, _, _ := getSystemMetrics.Call(77) // SM_YVIRTUALSCREEN
					vw, _, _ := getSystemMetrics.Call(78) // SM_CXVIRTUALSCREEN
					vh, _, _ := getSystemMetrics.Call(79) // SM_CYVIRTUALSCREEN
					// SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) MUST succeed so DXGI capture
					// bypasses this black overlay while physical monitors appear pitch black.
					ok, _, _ := setWindowDisplayAffinityW.Call(hwnd, wdaExcludeFromCapture)
					if ok == 0 {
						showWindowW.Call(hwnd, 0)
						active = false
						cmd.reply <- privacyReply{active: false, note: "当前 Windows 版本不支持免驱动隐私黑幕（需 Win10 2004 及以上）"}
						continue
					}
					const hwndTopmost = ^uintptr(0) // -1
					const swpNoActivate = 0x0010
					const swpShowWindow = 0x0040
					setWindowPos.Call(hwnd, hwndTopmost, vx, vy, vw, vh, swpNoActivate|swpShowWindow)
					active = true
					cmd.reply <- privacyReply{active: true}
				default:
					return 0
				}
			}
		case wmPrivacyQuit:
			showWindowW.Call(hwnd, 0)
			destroyWindowW.Call(hwnd)
			return 0
		case 0x2: // WM_DESTROY
			postQuitMessageW.Call(0)
			return 0
		}
		ret, _, _ := defWindowProcW.Call(hwnd, uintptr(id), wp, lp)
		return ret
	})

	wc := wndClassW{
		callback: proc,
		module:   inst,
		brush:    blackBrush,
		name:     className,
	}
	registerClassW.Call(uintptr(unsafe.Pointer(&wc)))

	// WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_LAYERED
	const exStyle = 0x00000008 | 0x00000080 | 0x08000000 | 0x00000020 | 0x00080000
	const style = 0x80000000 // WS_POPUP
	hwnd, _, _ := createWindowExW.Call(exStyle, uintptr(unsafe.Pointer(className)), 0, style, 0, 0, 1, 1, 0, 0, inst, 0)
	if hwnd != 0 {
		setLayeredWindowAttributesW.Call(hwnd, 0, 255, 0x00000002) // LWA_ALPHA = 255 (opaque black)
		p.hwndVal.Store(hwnd)
	}
	close(p.ready)
	if hwnd == 0 {
		return
	}
	var m msgW
	for {
		n, _, _ := getMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(n) <= 0 {
			break
		}
		translateMessageW.Call(uintptr(unsafe.Pointer(&m)))
		dispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	_ = active
	runtime.KeepAlive(proc)
}
