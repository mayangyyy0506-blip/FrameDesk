//go:build windows && amd64

package media

/*
#include <opus.h>
#include "media.h"
*/
import "C"

import (
	"errors"
	"math"
	"sync"
	"sync/atomic"
	"unsafe"
)

// AudioPlayer decodes incoming Opus RTP packets (Win->Win) or raw 48kHz stereo
// PCM16 frames (Win->Mac) and renders them via low-latency WASAPI playback.
type AudioPlayer struct {
	mu      sync.Mutex
	out     unsafe.Pointer
	dec     *C.OpusDecoder
	pcmBuf  [5760 * 2]C.short
	volBits atomic.Uint32
	muted   atomic.Bool
	bgMuted atomic.Bool
}

func OpenAudioPlayer() (*AudioPlayer, error) {
	var msg [256]C.char
	out := C.audio_out_open(&msg[0], 256)
	if out == nil {
		return nil, errors.New("无法初始化本机声音输出 · " + C.GoString(&msg[0]))
	}
	var errCode C.int
	dec := C.opus_decoder_create(48000, 2, &errCode)
	if dec == nil {
		C.audio_out_close(out)
		return nil, errors.New("无法初始化 Opus 解码器")
	}
	p := &AudioPlayer{out: out, dec: dec}
	p.SetVolume(1.0)
	return p, nil
}

func (p *AudioPlayer) SetVolume(v float32) {
	if v < 0 {
		v = 0
	}
	if v > 1 {
		v = 1
	}
	p.volBits.Store(math.Float32bits(v))
}

func (p *AudioPlayer) Volume() float32 {
	return math.Float32frombits(p.volBits.Load())
}

func (p *AudioPlayer) SetMuted(m bool)           { p.muted.Store(m) }
func (p *AudioPlayer) Muted() bool               { return p.muted.Load() }
func (p *AudioPlayer) SetBackgroundMuted(m bool) { p.bgMuted.Store(m) }

func (p *AudioPlayer) effectiveVolume() float32 {
	if p.muted.Load() || p.bgMuted.Load() {
		return 0
	}
	return p.Volume()
}

func (p *AudioPlayer) PlayOpus(payload []byte) {
	if p == nil || len(payload) == 0 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.out == nil || p.dec == nil {
		return
	}
	frames := int(C.opus_decode(p.dec, (*C.uchar)(unsafe.Pointer(&payload[0])), C.opus_int32(len(payload)), &p.pcmBuf[0], 5760, 0))
	if frames > 0 {
		C.audio_out_write(p.out, &p.pcmBuf[0], C.int(frames), C.float(p.effectiveVolume()))
	}
}

func (p *AudioPlayer) PlayPCM16(raw []byte) {
	if p == nil || len(raw) < 4 {
		return
	}
	// Strip optional "PCM1" 4-byte framing header sent by MacHost audio channel.
	if len(raw) >= 4 && raw[0] == 'P' && raw[1] == 'C' && raw[2] == 'M' && raw[3] == '1' {
		raw = raw[4:]
	}
	frames := len(raw) / 4
	if frames <= 0 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.out == nil {
		return
	}
	C.audio_out_write(p.out, (*C.short)(unsafe.Pointer(&raw[0])), C.int(frames), C.float(p.effectiveVolume()))
}

func (p *AudioPlayer) Close() {
	if p == nil {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.dec != nil {
		C.opus_decoder_destroy(p.dec)
		p.dec = nil
	}
	if p.out != nil {
		C.audio_out_close(p.out)
		p.out = nil
	}
}
