//go:build windows && amd64

package desk

import (
	"sync"
	"unicode/utf8"
	"unsafe"
)

var (
	getCursorInfo   = user32.NewProc("GetCursorInfo")
	getClipSeqNum   = user32.NewProc("GetClipboardSequenceNumber")
	stockCursorOnce sync.Once
	stockCursors    map[uintptr]string
)

type cursorInfo struct {
	cbSize      uint32
	flags       uint32
	hCursor     uintptr
	ptScreenPos struct{ x, y int32 }
}

func initStockCursors() {
	stockCursorOnce.Do(func() {
		stockCursors = make(map[uintptr]string, 12)
		load := func(id uintptr, name string) {
			if h, _, _ := loadCursor.Call(0, id); h != 0 {
				stockCursors[h] = name
			}
		}
		load(32512, "arrow")      // IDC_ARROW
		load(32513, "ibeam")      // IDC_IBEAM
		load(32514, "wait")       // IDC_WAIT
		load(32515, "crosshair")  // IDC_CROSS
		load(32642, "resizeNWSE") // IDC_SIZENWSE
		load(32643, "resizeNESW") // IDC_SIZENESW
		load(32644, "resizeEW")   // IDC_SIZEWE
		load(32645, "resizeNS")   // IDC_SIZENS
		load(32646, "move")       // IDC_SIZEALL
		load(32648, "notAllowed") // IDC_NO
		load(32649, "hand")       // IDC_HAND
		load(32650, "wait")       // IDC_APPSTARTING
	})
}

// CurrentCursorShape inspects the active Windows cursor handle and returns a
// canonical cross-platform cursor shape identifier.
func CurrentCursorShape() string {
	initStockCursors()
	var ci cursorInfo
	ci.cbSize = uint32(unsafe.Sizeof(ci))
	if ok, _, _ := getCursorInfo.Call(uintptr(unsafe.Pointer(&ci))); ok == 0 || ci.flags&1 == 0 {
		return "arrow"
	}
	if name, ok := stockCursors[ci.hCursor]; ok {
		return name
	}
	return "arrow"
}

// CursorResourceID maps a canonical shape name to a Windows stock cursor ID.
func CursorResourceID(shape string) uintptr {
	switch shape {
	case "ibeam":
		return 32513
	case "wait":
		return 32514
	case "crosshair":
		return 32515
	case "resizeNWSE":
		return 32642
	case "resizeNESW":
		return 32643
	case "resizeEW":
		return 32644
	case "resizeNS":
		return 32645
	case "move":
		return 32646
	case "notAllowed":
		return 32648
	case "hand":
		return 32649
	default:
		return 32512
	}
}

func ClipboardSequence() uint32 {
	n, _, _ := getClipSeqNum.Call()
	return uint32(n)
}

func ReadClipboardText() string {
	s := readClip(0)
	if len(s) == 0 || len(s) > 6000 || !utf8.ValidString(s) {
		return ""
	}
	return s
}

func WriteClipboardText(text string) {
	if len(text) == 0 || len(text) > 6000 || !utf8.ValidString(text) {
		return
	}
	_ = clip(0, text)
}

var setThreadExecState = kernel32.NewProc("SetThreadExecutionState")

// SetKeepAwake prevents Windows from sleeping or turning off the display
// pipeline while a resident remote session is active.
func SetKeepAwake(on bool) {
	const (
		esContinuous      = 0x80000000
		esSystemRequired  = 0x00000001
		esDisplayRequired = 0x00000002
	)
	if on {
		setThreadExecState.Call(esContinuous | esSystemRequired | esDisplayRequired)
	} else {
		setThreadExecState.Call(esContinuous)
	}
}
