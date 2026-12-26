//go:build windows && amd64

package media

/*
#cgo CXXFLAGS: -std=c++17 -O2
#cgo CFLAGS: -I${SRCDIR}/../../../.build/deps/opus-1.5.2/include
#cgo LDFLAGS: -L${SRCDIR}/../../../.build/deps/opus-1.5.2/include/../.libs -lopus -ld3d11 -ldxgi -ldxguid -lmfplat -lmfuuid -lmf -lole32 -loleaut32 -luuid -luser32 -lgdi32 -lksuser -lstrmiids
#include <opus.h>
#include "media.h"
*/
import "C"

import (
	"context"
	"errors"
	"runtime"
	"sync/atomic"
	"time"
	"unsafe"

	"framedesk/internal/link"
)

type Desktop struct{ Status func(string) }

func (d Desktop) Video(ctx context.Context, q link.Quality, key *atomic.Bool, send func([]byte, time.Duration) error, notify func(string)) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	var msg [256]C.char
	v := C.video_open(C.int(q.Width), C.int(q.Height), C.int(q.FPS), C.int(q.Kbps), &msg[0], 256)
	if v == nil {
		return errors.New("无法启动桌面共享 · " + C.GoString(&msg[0]))
	}
	defer C.video_close(v)
	data := make([]byte, 8<<20)
	lastInfo := ""
	previous := time.Now()
	for ctx.Err() == nil {
		var force C.int
		if key.Swap(false) {
			force = 1
		}
		n := int(C.video_read(v, (*C.uchar)(unsafe.Pointer(&data[0])), C.int(len(data)), force))
		if n < 0 {
			return errors.New("桌面采集中断 · " + C.GoString(C.video_error(v)))
		}
		if n == 0 {
			continue
		}
		if info := C.GoString(C.video_info(v)); info != lastInfo {
			lastInfo = info
			notify(info)
			d.Status(info)
		}
		now := time.Now()
		if err := send(data[:n], now.Sub(previous)); err != nil {
			return err
		}
		previous = now
	}
	return ctx.Err()
}

func (d Desktop) Audio(ctx context.Context, send func([]byte, time.Duration) error) error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	var msg [256]C.char
	a := C.audio_open(&msg[0], 256)
	if a == nil {
		return errors.New(C.GoString(&msg[0]))
	}
	defer C.audio_close(a)
	var code C.int
	enc := C.opus_encoder_create(48000, 2, C.OPUS_APPLICATION_AUDIO, &code)
	if enc == nil {
		return errors.New("Opus 初始化失败")
	}
	defer C.opus_encoder_destroy(enc)
	var pcm [1920]C.short
	var compressed [4000]C.uchar
	filled := 0
	next := time.Now().Add(20 * time.Millisecond)
	for ctx.Err() == nil {
		n := int(C.audio_read(a, &pcm[filled*2], C.int(960-filled)))
		if n < 0 {
			return errors.New("系统音频已中断")
		}
		filled += n
		if filled < 960 && time.Now().Before(next) {
			time.Sleep(time.Millisecond * 2)
			continue
		}
		if filled < 960 {
			clear(pcm[filled*2:])
		}
		n = int(C.opus_encode(enc, &pcm[0], 960, &compressed[0], 4000))
		if n < 0 {
			return errors.New("Opus 编码失败")
		}
		if err := send(unsafe.Slice((*byte)(unsafe.Pointer(&compressed[0])), n), 20*time.Millisecond); err != nil {
			return err
		}
		filled = 0
		next = next.Add(20 * time.Millisecond)
		if time.Since(next) > 100*time.Millisecond {
			next = time.Now().Add(20 * time.Millisecond)
		}
	}
	return ctx.Err()
}
