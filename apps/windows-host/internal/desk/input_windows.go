//go:build windows && amd64

package desk

import (
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	user32    = windows.NewLazySystemDLL("user32.dll")
	sendInput = user32.NewProc("SendInput")
	mapKey    = user32.NewProc("MapVirtualKeyW")
	keyState  = user32.NewProc("GetAsyncKeyState")
)

func send(events []nativeEvent) int {
	n, _, _ := sendInput.Call(uintptr(len(events)), uintptr(unsafe.Pointer(&events[0])), unsafe.Sizeof(events[0]))
	return int(n)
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

// Apply must only be called by the authorized session's input loop.
func (i *Input) Apply(msg []byte) error {
	return i.apply(msg, send, localDown)
}

func (i *Input) Release() {
	if i.release(send) != nil {
		_ = i.release(send)
	}
}
