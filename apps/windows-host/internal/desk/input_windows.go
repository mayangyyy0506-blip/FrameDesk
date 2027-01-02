//go:build windows && amd64

package desk

import (
	"math"
	"sync/atomic"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32            = windows.NewLazySystemDLL("user32.dll")
	sendInput         = user32.NewProc("SendInput")
	mapKey            = user32.NewProc("MapVirtualKeyW")
	keyState          = user32.NewProc("GetAsyncKeyState")
	setCursorPos      = user32.NewProc("SetCursorPos")
	getSystemMetrics  = user32.NewProc("GetSystemMetrics")
	lastCursorPixel   atomic.Uint64
	lastCursorSetNano atomic.Int64
)

func send(events []nativeEvent) int {
	n, _, _ := sendInput.Call(uintptr(len(events)), uintptr(unsafe.Pointer(&events[0])), unsafe.Sizeof(events[0]))
	return int(n)
}

func setCursorNormalized(x, y float64) {
	sw, _, _ := getSystemMetrics.Call(0) // SM_CXSCREEN
	sh, _, _ := getSystemMetrics.Call(1) // SM_CYSCREEN
	if sw == 0 || sh == 0 {
		return
	}
	px := int(math.Round(x * float64(sw-1)))
	py := int(math.Round(y * float64(sh-1)))
	if px < 0 {
		px = 0
	}
	if py < 0 {
		py = 0
	}
	packed := (uint64(uint32(px)) << 32) | uint64(uint32(py))
	now := time.Now().UnixNano()
	if lastCursorPixel.Load() == packed && now-lastCursorSetNano.Load() < int64(40*time.Millisecond) {
		return
	}
	lastCursorPixel.Store(packed)
	lastCursorSetNano.Store(now)
	setCursorPos.Call(uintptr(px), uintptr(py))
}

func localDown(c control) bool {
	var vk uintptr
	if c.key {
		scan := uintptr(c.code & 0xff)
		if c.code&0x100 != 0 {
			scan |= 0xe000
		}
		vk, _, _ = mapKey.Call(scan, 3) // MAPVK_VSC_TO_VK_EX
	} else {
		vk = [...]uintptr{1, 2, 4, 5, 6}[c.code]
	}
	if vk == 0 {
		return false
	}
	state, _, _ := keyState.Call(vk)
	return state&0x8000 != 0
}

// IsElevated reports whether the current Windows process runs with Administrator privileges.
func IsElevated() bool {
	var token windows.Token
	if err := windows.OpenProcessToken(windows.CurrentProcess(), windows.TOKEN_QUERY, &token); err != nil {
		return false
	}
	defer token.Close()
	return token.IsElevated()
}

// ShowDesktop minimizes or restores all windows (Win+D) on Windows.
func ShowDesktop() {
	events := []nativeEvent{
		keyboard(0x5b, 8|1),     // Left Win down (extended scan 0x5B)
		keyboard(0x20, 8),       // D down (scan 0x20)
		keyboard(0x20, 8|2),     // D up
		keyboard(0x5b, 8|1|2),   // Left Win up
	}
	send(events)
}

// Apply must only be called by the authorized session's input loop.
func (i *Input) Apply(msg []byte) error {
	return i.applyWithCursor(msg, send, localDown, setCursorNormalized)
}

func (i *Input) Release() {
	if i.release(send) != nil {
		_ = i.release(send)
	}
}
