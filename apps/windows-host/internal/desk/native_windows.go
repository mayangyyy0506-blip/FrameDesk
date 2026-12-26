//go:build windows && amd64

package desk

import (
	"runtime"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32         = windows.NewLazySystemDLL("kernel32.dll")
	gdi32            = windows.NewLazySystemDLL("gdi32.dll")
	getModuleHandle  = kernel32.NewProc("GetModuleHandleW")
	registerClass    = user32.NewProc("RegisterClassW")
	createWindow     = user32.NewProc("CreateWindowExW")
	showWindow       = user32.NewProc("ShowWindow")
	setWindowPos     = user32.NewProc("SetWindowPos")
	setWindowText    = user32.NewProc("SetWindowTextW")
	defWindowProc    = user32.NewProc("DefWindowProcW")
	destroyWindow    = user32.NewProc("DestroyWindow")
	postQuit         = user32.NewProc("PostQuitMessage")
	getMessage       = user32.NewProc("GetMessageW")
	translate        = user32.NewProc("TranslateMessage")
	dispatch         = user32.NewProc("DispatchMessageW")
	dialogMsg        = user32.NewProc("IsDialogMessageW")
	sendMessage      = user32.NewProc("SendMessageW")
	enableWindow     = user32.NewProc("EnableWindow")
	setFocus         = user32.NewProc("SetFocus")
	setTimer         = user32.NewProc("SetTimer")
	adjustRect       = user32.NewProc("AdjustWindowRectEx")
	beginPaint       = user32.NewProc("BeginPaint")
	endPaint         = user32.NewProc("EndPaint")
	invalidate       = user32.NewProc("InvalidateRect")
	drawText         = user32.NewProc("DrawTextW")
	fillRect         = user32.NewProc("FillRect")
	registerHotkey   = user32.NewProc("RegisterHotKey")
	unregisterHotkey = user32.NewProc("UnregisterHotKey")
	loadCursor       = user32.NewProc("LoadCursorW")
	loadIcon         = user32.NewProc("LoadIconW")
	createFont       = gdi32.NewProc("CreateFontW")
	createBrush      = gdi32.NewProc("CreateSolidBrush")
	deleteObject     = gdi32.NewProc("DeleteObject")
	setTextColor     = gdi32.NewProc("SetTextColor")
	setBkMode        = gdi32.NewProc("SetBkMode")
	selectObject     = gdi32.NewProc("SelectObject")
)

type rect struct{ left, top, right, bottom int32 }
type windowClass struct {
	style                       uint32
	callback                    uintptr
	classExtra, windowExtra     int32
	module, icon, cursor, brush uintptr
	menu, name                  *uint16
}

type windowMessage struct {
	hwnd    uintptr
	id      uint32
	wp, lp  uintptr
	time    uint32
	x, y    int32
	private uint32
}

type paintStruct struct {
	dc              uintptr
	erase           int32
	bounds          rect
	restore, update int32
	reserved        [32]byte
}

func wide(s string) *uint16 {
	p, _ := windows.UTF16PtrFromString(strings.ReplaceAll(s, "\x00", ""))
	return p
}

func clip(hwnd uintptr, text string) bool {
	words, err := windows.UTF16FromString(text)
	if err != nil || text == "" {
		return false
	}
	success, _, _ := user32.NewProc("OpenClipboard").Call(hwnd)
	if success == 0 {
		return false
	}
	defer user32.NewProc("CloseClipboard").Call()
	n := uintptr(len(words) * 2)
	h, _, _ := kernel32.NewProc("GlobalAlloc").Call(2, n)
	if h == 0 {
		return false
	}
	dst, _, _ := kernel32.NewProc("GlobalLock").Call(h)
	if dst != 0 {
		windows.NewLazySystemDLL("ntdll.dll").NewProc("RtlMoveMemory").Call(dst, uintptr(unsafe.Pointer(&words[0])), n)
		kernel32.NewProc("GlobalUnlock").Call(h)
		emptied, _, _ := user32.NewProc("EmptyClipboard").Call()
		if emptied != 0 {
			result, _, _ := user32.NewProc("SetClipboardData").Call(13, h) // CF_UNICODETEXT
			if result != 0 {
				return true
			} // clipboard now owns this allocation
		}
	}
	kernel32.NewProc("GlobalFree").Call(h)
	return false
}

func readClip(hwnd uintptr) string {
	ok, _, _ := user32.NewProc("OpenClipboard").Call(hwnd)
	if ok == 0 {
		return ""
	}
	defer user32.NewProc("CloseClipboard").Call()
	h, _, _ := user32.NewProc("GetClipboardData").Call(13) // CF_UNICODETEXT
	if h == 0 {
		return ""
	}
	size, _, _ := kernel32.NewProc("GlobalSize").Call(h)
	if size < 2 || size > 16384 {
		return ""
	}
	ptr, _, _ := kernel32.NewProc("GlobalLock").Call(h)
	if ptr == 0 {
		return ""
	}
	defer kernel32.NewProc("GlobalUnlock").Call(h)
	words := make([]uint16, size/2)
	windows.NewLazySystemDLL("ntdll.dll").NewProc("RtlMoveMemory").Call(uintptr(unsafe.Pointer(&words[0])), ptr, uintptr(len(words)*2))
	return windows.UTF16ToString(words)
}

func getControlText(hwnd uintptr) string {
	n, _, _ := user32.NewProc("GetWindowTextLengthW").Call(hwnd)
	if n == 0 || n > 2048 {
		return ""
	}
	buf := make([]uint16, n+1)
	user32.NewProc("GetWindowTextW").Call(hwnd, uintptr(unsafe.Pointer(&buf[0])), n+1)
	return windows.UTF16ToString(buf)
}

func (w *window) rect(x, y, width, height int) rect {
	return rect{int32(w.px(x)), int32(w.px(y)), int32(w.px(x + width)), int32(w.px(y + height))}
}

func (w *window) px(v int) uintptr {
	return uintptr((v*w.dpi + 48) / 96)
}

func (w *window) brush(rgb uintptr) uintptr {
	b, _, _ := createBrush.Call(rgb)
	w.resources = append(w.resources, b)
	return b
}

func (w *window) font(family string, size, weight int) uintptr {
	h, _, _ := createFont.Call(-w.px(size), 0, 0, 0, uintptr(weight), 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(wide(family))))
	w.resources = append(w.resources, h)
	return h
}

func (w *window) fill(dc, brush uintptr, x, y, width, height int) {
	r := w.rect(x, y, width, height)
	fillRect.Call(dc, uintptr(unsafe.Pointer(&r)), brush)
}

func (w *window) label(dc, font, color uintptr, x, y, width, height int, content string) {
	r := w.rect(x, y, width, height)
	previous, _, _ := selectObject.Call(dc, font)
	setTextColor.Call(dc, color)
	// DT_NOPREFIX | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS
	drawText.Call(dc, uintptr(unsafe.Pointer(wide(content))), ^uintptr(0), uintptr(unsafe.Pointer(&r)), 0x8824)
	selectObject.Call(dc, previous)
}

func (w *window) platformInit() {
	user32.NewProc("SetProcessDPIAware").Call()
	dpiProc := user32.NewProc("GetDpiForSystem")
	w.dpi = 96
	if dpiProc.Find() == nil {
		dpi, _, _ := dpiProc.Call()
		if dpi > 0 {
			w.dpi = int(dpi)
		}
	}
	w.instance, _, _ = getModuleHandle.Call(0)
	w.white = w.brush(0xffffff)
	w.panel = w.brush(0xfcf7f3)
	w.sidebarBg = w.brush(0x3a2417) // deep navy (COLORREF BGR: #17243a)
	w.brand = w.brush(accent)
	w.danger = w.brush(red)
	w.body = w.font("Microsoft YaHei UI", 15, 400)
	w.small = w.font("Microsoft YaHei UI", 13, 400)
	w.title = w.font("Microsoft YaHei UI", 21, 600)
	w.code = w.font("Consolas", 26, 600)
}

func (w *window) register() error {
	icon, _, _ := loadIcon.Call(w.instance, 1)
	if icon == 0 {
		icon, _, _ = loadIcon.Call(0, 32512)
	}
	cursor, _, _ := loadCursor.Call(0, 32512)
	class := windowClass{callback: windows.NewCallback(w.proc), module: w.instance, icon: icon, cursor: cursor, name: wide("FrameDeskHost")}
	atom, _, err := registerClass.Call(uintptr(unsafe.Pointer(&class)))
	runtime.KeepAlive(class)
	if atom == 0 {
		return err
	}
	return nil
}
