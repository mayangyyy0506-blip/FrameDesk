//go:build windows && amd64

package display

import (
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32                  = windows.NewLazySystemDLL("user32.dll")
	enumDisplayDevicesW     = user32.NewProc("EnumDisplayDevicesW")
	enumDisplaySettingsW    = user32.NewProc("EnumDisplaySettingsW")
	changeDisplaySettingsEx = user32.NewProc("ChangeDisplaySettingsExW")
	enumWindows             = user32.NewProc("EnumWindows")
	isWindow                = user32.NewProc("IsWindow")
	isWindowVisible         = user32.NewProc("IsWindowVisible")
	getWindowPlacement      = user32.NewProc("GetWindowPlacement")
	setWindowPlacement      = user32.NewProc("SetWindowPlacement")
	getWindowRect           = user32.NewProc("GetWindowRect")
	setWindowPos            = user32.NewProc("SetWindowPos")
	getWindowLongPtrW       = user32.NewProc("GetWindowLongPtrW")
	getSystemMetrics        = user32.NewProc("GetSystemMetrics")
)

const (
	displayDeviceAttachedToDesktop = 0x00000001
	displayDevicePrimaryDevice     = 0x00000004
	enumCurrentSettings            = ^uint32(0) // -1
	dmPosition                     = 0x00000020
	dmBitsPerPel                   = 0x00040000
	dmPelsWidth                    = 0x00080000
	dmPelsHeight                   = 0x00100000
	dmDisplayFrequency             = 0x00400000
	cdsUpdateRegistry              = 0x00000001
	cdsSetPrimary                  = 0x00000010
	cdsNoReset                     = 0x10000000
)

type displayDeviceW struct {
	cb           uint32
	deviceName   [32]uint16
	deviceString [128]uint16
	stateFlags   uint32
	deviceID     [128]uint16
	deviceKey    [128]uint16
}

// DEVMODEW layout on Windows amd64 (220 bytes).
type devModeW struct {
	deviceName    [32]uint16
	specVersion   uint16
	driverVersion uint16
	size          uint16
	driverExtra   uint16
	fields        uint32
	posX          int32
	posY          int32
	orientation   uint32
	fixedOutput   uint32
	color         int16
	duplex        int16
	yResolution   int16
	ttOption      int16
	collate       int16
	formName      [32]uint16
	logPixels     uint16
	bitsPerPel    uint32
	pelsWidth     uint32
	pelsHeight    uint32
	displayFlags  uint32
	displayFreq   uint32
	icmMethod     uint32
	icmIntent     uint32
	mediaType     uint32
	ditherType    uint32
	reserved1     uint32
	reserved2     uint32
	panningWidth  uint32
	panningHeight uint32
}

type winRect struct{ left, top, right, bottom int32 }
type winPoint struct{ x, y int32 }
type windowPlacement struct {
	length           uint32
	flags            uint32
	showCmd          uint32
	ptMinPosition    winPoint
	ptMaxPosition    winPoint
	rcNormalPosition winRect
}

type winController struct {
	mu          sync.Mutex
	stateDir    string
	active      bool
	snapshot    Snapshot
	ccdSnapshot *ccdSnapshot
	curtain     *privacyCurtain
}

func NewController(stateDir string) Controller {
	return &winController{
		stateDir: stateDir,
		curtain:  newPrivacyCurtain(),
	}
}

func (c *winController) RecoverPending() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if snap, ok := LoadSnapshot(c.stateDir); ok {
		restoreMonitors(snap.Monitors)
		ClearSnapshot(c.stateDir)
	}
}

func (c *winController) Prepare(targetW, targetH int, privacy bool) AdaptResult {
	c.mu.Lock()
	defer c.mu.Unlock()

	monitors, hasVirtual := enumerateMonitors()
	if !c.active && len(monitors) > 0 {
		wins := captureWindows(c.curtain.hwnd())
		c.snapshot = Snapshot{Monitors: monitors, Windows: wins}
		if ccd, err := captureCCDSnapshot(); err == nil {
			c.ccdSnapshot = ccd
		}
		_ = SaveSnapshot(c.stateDir, c.snapshot)
		c.active = true
	}

	var primary *SavedMonitor
	for i := range monitors {
		if monitors[i].Primary {
			primary = &monitors[i]
			break
		}
	}
	if primary == nil && len(monitors) > 0 {
		primary = &monitors[0]
	}

	res := AdaptResult{
		HasVirtualDisplay: hasVirtual,
		CoalescedDisplays: len(monitors),
	}

	// Step 1: Coalesce multi-monitor setup into the single primary display.
	if len(monitors) > 1 && primary != nil {
		changed := false
		for _, m := range monitors {
			if m.DeviceName == primary.DeviceName {
				continue
			}
			var dm devModeW
			dm.size = uint16(unsafe.Sizeof(dm))
			dm.fields = dmPosition | dmPelsWidth | dmPelsHeight
			dm.pelsWidth = 0
			dm.pelsHeight = 0
			dev, _ := windows.UTF16PtrFromString(m.DeviceName)
			r, _, _ := changeDisplaySettingsEx.Call(uintptr(unsafe.Pointer(dev)), uintptr(unsafe.Pointer(&dm)), 0, cdsUpdateRegistry|cdsNoReset, 0)
			if r == 0 {
				changed = true
			}
		}
		if changed {
			changeDisplaySettingsEx.Call(0, 0, 0, 0, 0)
			time.Sleep(300 * time.Millisecond)
		}
	}

	// Step 2: Adapt primary display resolution to match controller aspect ratio & size.
	if primary != nil {
		res.Width = primary.Width
		res.Height = primary.Height
		if targetW >= 320 && targetH >= 180 {
			modes := enumerateModes(primary.DeviceName)
			if best, exact, ok := SelectBestMode(modes, targetW, targetH); ok {
				res.ExactAspect = exact
				if best.Width != primary.Width || best.Height != primary.Height {
					var dm devModeW
					dm.size = uint16(unsafe.Sizeof(dm))
					dm.fields = dmPelsWidth | dmPelsHeight | dmBitsPerPel
					dm.pelsWidth = uint32(best.Width)
					dm.pelsHeight = uint32(best.Height)
					dm.bitsPerPel = 32
					if best.Refresh > 0 {
						dm.fields |= dmDisplayFrequency
						dm.displayFreq = uint32(best.Refresh)
					}
					dev, _ := windows.UTF16PtrFromString(primary.DeviceName)
					r, _, _ := changeDisplaySettingsEx.Call(uintptr(unsafe.Pointer(dev)), uintptr(unsafe.Pointer(&dm)), 0, 0, 0)
					if r == 0 {
						res.Width = best.Width
						res.Height = best.Height
						time.Sleep(300 * time.Millisecond)
					}
				}
			}
		}
		pullWindowsIntoWorkArea(res.Width, res.Height, c.curtain.hwnd())
	}

	// Step 3: Enable zero-driver privacy curtain if requested.
	if privacy {
		active, note := c.curtain.setEnabled(true)
		res.PrivacyActive = active
		res.PrivacyNote = note
	} else {
		c.curtain.setEnabled(false)
	}
	return res
}

func (c *winController) SetPrivacy(enabled bool) (bool, string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.curtain.setEnabled(enabled)
}

func (c *winController) Restore() {
	c.mu.Lock()
	c.curtain.setEnabled(false)
	if !c.active {
		c.mu.Unlock()
		return
	}
	snap := c.snapshot
	ccdSnap := c.ccdSnapshot
	c.active = false
	c.snapshot = Snapshot{}
	c.ccdSnapshot = nil
	// Prefer exact Windows CCD topology restore (preserves Duplicate/Clone mode, primary display & exact positions).
	restoredViaCCD := false
	if ccdSnap != nil {
		if err := applyCCDSnapshot(ccdSnap); err == nil {
			restoredViaCCD = true
		}
	}
	if !restoredViaCCD {
		restoreMonitors(snap.Monitors)
	}
	ClearSnapshot(c.stateDir)
	c.mu.Unlock()

	if len(snap.Windows) > 0 {
		time.Sleep(220 * time.Millisecond)
		c.mu.Lock()
		stillIdle := !c.active
		c.mu.Unlock()
		if stillIdle {
			restoreWindows(snap.Windows)
			// Second confirmation pass after DWM/Explorer finishes WM_DISPLAYCHANGE repositioning.
			go func(wins []SavedWindow) {
				time.Sleep(380 * time.Millisecond)
				c.mu.Lock()
				idle := !c.active
				c.mu.Unlock()
				if idle {
					restoreWindows(wins)
				}
			}(snap.Windows)
		}
	}
}

func (c *winController) Close() {
	c.Restore()
	c.curtain.close()
}

func enumerateMonitors() ([]SavedMonitor, bool) {
	var list []SavedMonitor
	hasVirtual := false
	for i := uint32(0); ; i++ {
		var dd displayDeviceW
		dd.cb = uint32(unsafe.Sizeof(dd))
		ok, _, _ := enumDisplayDevicesW.Call(0, uintptr(i), uintptr(unsafe.Pointer(&dd)), 0)
		if ok == 0 {
			break
		}
		desc := windows.UTF16ToString(dd.deviceString[:])
		if IsVirtualAdapterName(desc) {
			hasVirtual = true
		}
		if dd.stateFlags&displayDeviceAttachedToDesktop == 0 {
			continue
		}
		name := windows.UTF16ToString(dd.deviceName[:])
		var dm devModeW
		dm.size = uint16(unsafe.Sizeof(dm))
		devPtr, _ := windows.UTF16PtrFromString(name)
		r, _, _ := enumDisplaySettingsW.Call(uintptr(unsafe.Pointer(devPtr)), uintptr(enumCurrentSettings), uintptr(unsafe.Pointer(&dm)))
		if r == 0 {
			continue
		}
		list = append(list, SavedMonitor{
			DeviceName: name,
			DeviceDesc: desc,
			Primary:    dd.stateFlags&displayDevicePrimaryDevice != 0,
			PosX:       dm.posX,
			PosY:       dm.posY,
			Width:      int(dm.pelsWidth),
			Height:     int(dm.pelsHeight),
			Refresh:    int(dm.displayFreq),
			Bits:       int(dm.bitsPerPel),
		})
	}
	return list, hasVirtual
}

func enumerateModes(deviceName string) []Mode {
	devPtr, _ := windows.UTF16PtrFromString(deviceName)
	var modes []Mode
	seen := make(map[[3]int]bool)
	for i := uint32(0); ; i++ {
		var dm devModeW
		dm.size = uint16(unsafe.Sizeof(dm))
		r, _, _ := enumDisplaySettingsW.Call(uintptr(unsafe.Pointer(devPtr)), uintptr(i), uintptr(unsafe.Pointer(&dm)))
		if r == 0 {
			break
		}
		key := [3]int{int(dm.pelsWidth), int(dm.pelsHeight), int(dm.displayFreq)}
		if seen[key] {
			continue
		}
		seen[key] = true
		modes = append(modes, Mode{
			Width:   int(dm.pelsWidth),
			Height:  int(dm.pelsHeight),
			Refresh: int(dm.displayFreq),
			Bits:    int(dm.bitsPerPel),
		})
	}
	return modes
}

func restoreMonitors(monitors []SavedMonitor) {
	if len(monitors) == 0 {
		return
	}
	applyTopology := func() {
		// Apply saved primary monitor first with CDS_SET_PRIMARY, then every secondary monitor,
		// always including DM_POSITION + full resolution/refresh so Windows preserves multi-screen layout.
		for pass := 0; pass < 2; pass++ {
			for _, m := range monitors {
				if (pass == 0) != m.Primary {
					continue
				}
				var dm devModeW
				dm.size = uint16(unsafe.Sizeof(dm))
				dm.fields = dmPosition | dmPelsWidth | dmPelsHeight | dmBitsPerPel
				dm.posX = m.PosX
				dm.posY = m.PosY
				dm.pelsWidth = uint32(m.Width)
				dm.pelsHeight = uint32(m.Height)
				dm.bitsPerPel = uint32(max(32, m.Bits))
				if m.Refresh > 0 {
					dm.fields |= dmDisplayFrequency
					dm.displayFreq = uint32(m.Refresh)
				}
				flags := uintptr(cdsUpdateRegistry | cdsNoReset)
				if m.Primary {
					flags |= cdsSetPrimary
				}
				dev, _ := windows.UTF16PtrFromString(m.DeviceName)
				changeDisplaySettingsEx.Call(uintptr(unsafe.Pointer(dev)), uintptr(unsafe.Pointer(&dm)), 0, flags, 0)
			}
		}
		changeDisplaySettingsEx.Call(0, 0, 0, 0, 0)
	}

	applyTopology()

	// Verify topology after GPU/DWM modeset settles; if any saved monitor is still detached
	// or at the wrong resolution/position, atomically re-apply the FULL multi-monitor topology
	// (never call single-monitor CDS_RESET without DM_POSITION or NULL reset!).
	monitorsMatch := func() bool {
		for _, m := range monitors {
			dev, _ := windows.UTF16PtrFromString(m.DeviceName)
			var cur devModeW
			cur.size = uint16(unsafe.Sizeof(cur))
			r, _, _ := enumDisplaySettingsW.Call(uintptr(unsafe.Pointer(dev)), uintptr(enumCurrentSettings), uintptr(unsafe.Pointer(&cur)))
			if r == 0 || int(cur.pelsWidth) != m.Width || int(cur.pelsHeight) != m.Height || cur.posX != m.PosX || cur.posY != m.PosY {
				return false
			}
		}
		return true
	}

	for attempt := 0; attempt < 2; attempt++ {
		time.Sleep(260 * time.Millisecond)
		if monitorsMatch() {
			return
		}
		applyTopology()
	}
}

func captureWindows(excludeHWND uintptr) []SavedWindow {
	var list []SavedWindow
	cb := syscall.NewCallback(func(hwnd, _ uintptr) uintptr {
		if hwnd == excludeHWND {
			return 1
		}
		vis, _, _ := isWindowVisible.Call(hwnd)
		if vis == 0 {
			return 1
		}
		exStyle, _, _ := getWindowLongPtrW.Call(hwnd, ^uintptr(19)) // GWL_EXSTYLE = -20
		if exStyle&0x80 != 0 {                                      // WS_EX_TOOLWINDOW
			return 1
		}
		var wp windowPlacement
		wp.length = uint32(unsafe.Sizeof(wp))
		ok, _, _ := getWindowPlacement.Call(hwnd, uintptr(unsafe.Pointer(&wp)))
		if ok == 0 {
			return 1
		}
		w := wp.rcNormalPosition.right - wp.rcNormalPosition.left
		h := wp.rcNormalPosition.bottom - wp.rcNormalPosition.top
		if w < 50 || h < 50 {
			return 1
		}
		list = append(list, SavedWindow{
			HWND:    uint64(hwnd),
			ShowCmd: wp.showCmd,
			Left:    wp.rcNormalPosition.left,
			Top:     wp.rcNormalPosition.top,
			Right:   wp.rcNormalPosition.right,
			Bottom:  wp.rcNormalPosition.bottom,
		})
		return 1
	})
	enumWindows.Call(cb, 0)
	return list
}

func pullWindowsIntoWorkArea(maxW, maxH int, excludeHWND uintptr) {
	if maxW <= 0 || maxH <= 0 {
		return
	}
	cb := syscall.NewCallback(func(hwnd, _ uintptr) uintptr {
		if hwnd == excludeHWND {
			return 1
		}
		vis, _, _ := isWindowVisible.Call(hwnd)
		if vis == 0 {
			return 1
		}
		exStyle, _, _ := getWindowLongPtrW.Call(hwnd, ^uintptr(19))
		if exStyle&0x80 != 0 {
			return 1
		}
		var r winRect
		if ok, _, _ := getWindowRect.Call(hwnd, uintptr(unsafe.Pointer(&r))); ok == 0 {
			return 1
		}
		w := int(r.right - r.left)
		h := int(r.bottom - r.top)
		if w < 50 || h < 50 {
			return 1
		}
		if int(r.left) >= 0 && int(r.top) >= 0 && int(r.right) <= maxW && int(r.bottom) <= maxH {
			return 1
		}
		nw := min(w, maxW-40)
		nh := min(h, maxH-60)
		nx := max(0, min(int(r.left), maxW-nw))
		ny := max(0, min(int(r.top), maxH-nh))
		const swpNoZOrder = 0x0004
		const swpNoActivate = 0x0010
		setWindowPos.Call(hwnd, 0, uintptr(nx), uintptr(ny), uintptr(nw), uintptr(nh), swpNoZOrder|swpNoActivate|0x4000) // SWP_ASYNCWINDOWPOS: never wait on a hung app
		return 1
	})
	enumWindows.Call(cb, 0)
}

func restoreWindows(wins []SavedWindow) {
	for _, w := range wins {
		hwnd := uintptr(w.HWND)
		if ok, _, _ := isWindow.Call(hwnd); ok == 0 {
			continue
		}
		var wp windowPlacement
		wp.length = uint32(unsafe.Sizeof(wp))
		if ok, _, _ := getWindowPlacement.Call(hwnd, uintptr(unsafe.Pointer(&wp))); ok == 0 {
			continue
		}
		wp.flags |= 0x0004 // WPF_ASYNCWINDOWPLACEMENT
		wp.rcNormalPosition = winRect{left: w.Left, top: w.Top, right: w.Right, bottom: w.Bottom}
		if w.ShowCmd > 0 {
			wp.showCmd = w.ShowCmd
		}
		setWindowPlacement.Call(hwnd, uintptr(unsafe.Pointer(&wp)))
	}
}
