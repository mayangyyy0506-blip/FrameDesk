//go:build windows && amd64

package media

/*
#include "media.h"
*/
import "C"

import (
	"errors"
	"unsafe"
)

type Viewer struct {
	handle unsafe.Pointer
}

func OpenViewer(hwnd uintptr) (*Viewer, error) {
	var msg [256]C.char
	h := C.viewer_open(C.ulonglong(hwnd), &msg[0], 256)
	if h == nil {
		return nil, errors.New("无法初始化画面解码器 · " + C.GoString(&msg[0]))
	}
	return &Viewer{handle: h}, nil
}

func (v *Viewer) Resize(width, height int) {
	if v != nil && v.handle != nil {
		C.viewer_resize(v.handle, C.int(width), C.int(height))
	}
}

func (v *Viewer) Decode(annexB []byte, fillMode bool) (presented, width, height int, err error) {
	if v == nil || v.handle == nil || len(annexB) == 0 {
		return 0, 0, 0, nil
	}
	var fill C.int
	if fillMode {
		fill = 1
	}
	var w, h C.int
	n := int(C.viewer_decode(v.handle, (*C.uchar)(unsafe.Pointer(&annexB[0])), C.int(len(annexB)), fill, &w, &h))
	if n < 0 {
		return 0, int(w), int(h), errors.New(C.GoString(C.viewer_error(v.handle)))
	}
	return n, int(w), int(h), nil
}

func (v *Viewer) Close() {
	if v != nil && v.handle != nil {
		C.viewer_close(v.handle)
		v.handle = nil
	}
}
