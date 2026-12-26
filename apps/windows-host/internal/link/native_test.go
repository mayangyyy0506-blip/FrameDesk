package link

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

// Only linked in go test. It never reads a screen or emits OS input.
type loopProbe struct {
	frame                             []byte
	second                            []byte
	received, releases, frames, sound atomic.Int32
}

func (p *loopProbe) Apply(b []byte) error {
	var m struct {
		Type string
		Scan int
		Down bool
	}
	if json.Unmarshal(b, &m) != nil || m.Type != "key" || m.Scan != 17 {
		return fmt.Errorf("unexpected packet")
	}
	p.received.Add(1)
	return nil
}
func (p *loopProbe) Release() { p.releases.Add(1) }
func (p *loopProbe) Audio(ctx context.Context, send func([]byte, time.Duration) error) error {
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-tick.C:
			// Standard Opus silence, no microphone or system sound.
			if err := send([]byte{0xf8, 0xff, 0xfe}, 20*time.Millisecond); err != nil {
				return err
			}
			p.sound.Add(1)
		}
	}
}
func (p *loopProbe) Video(ctx context.Context, q Quality, force *atomic.Bool, send func([]byte, time.Duration) error, notify func(string)) error {
	if q.Width == 3840 {
		return fmt.Errorf("test source cannot encode requested size")
	}
	frame := p.frame
	if q.Width == 1280 {
		frame = p.second
	}
	tick := time.NewTicker(time.Second / 30)
	defer tick.Stop()
	notify("H.264 test source")
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-tick.C:
			if err := send(frame, time.Second/30); err != nil {
				return err
			}
			p.frames.Add(1)
		}
	}
}
func TestNativePeer(t *testing.T) {
	peers := interfaces()
	dir := os.Getenv("FRAMEDESK_FIXTURE")
	if dir == "" {
		t.Skip("run tools/test-native.sh to supply the local media fixture")
	}
	data, e := os.ReadFile(filepath.Join(dir, "test.h264"))
	if e != nil {
		t.Fatal(e)
	}
	if len(peers) == 0 {
		t.Fatal("local network required")
	}
	local := peers[0].Addr()
	mode := os.Getenv("FRAMEDESK_MODE")
	var approved atomic.Int32
	second, e := os.ReadFile(filepath.Join(dir, "second.h264"))
	if e != nil {
		t.Fatal(e)
	}
	p := &loopProbe{frame: data, second: second}
	ui := UI{
		Approve: func(peer, digits string) (bool, bool, bool) {
			b, err := os.ReadFile(filepath.Join(dir, "digits"))
			if err != nil || string(b) != digits || peer != local.String() {
				return false, false, false
			}
			t.Log("peer certificate matches")
			approved.Add(1)
			if mode == "deny" || mode == "wrong" {
				return false, false, false
			}
			if mode == "watch" {
				return false, false, true
			}
			return true, true, true
		},
		Connected: func(s string) { t.Log("connected", s) },
	}
	h, inv, e := listen(netip.PrefixFrom(local, 32), 0, ui, p, p)
	if e != nil {
		t.Fatal(e)
	}
	timer := time.AfterFunc(30*time.Second, h.Stop)
	defer timer.Stop()
	if mode == "wrong" {
		go func() {
			for h.ctx.Err() == nil {
				if _, e := os.Stat(filepath.Join(dir, "ended")); e == nil {
					h.Stop()
					return
				}
				time.Sleep(20 * time.Millisecond)
			}
		}()
	}
	if e := os.WriteFile(filepath.Join(dir, "invite"), []byte(inv), 0600); e != nil {
		t.Fatal(e)
	}
	reason := h.Serve()
	t.Log("end", reason, "packets", p.received.Load(), "releases", p.releases.Load(), "frames", p.frames.Load(), "silent audio samples", p.sound.Load())
	switch mode {
	case "wrong", "deny":
		if (mode == "wrong" && (h.claimed.Load() || approved.Load() != 0)) || (mode == "deny" && approved.Load() != 1) || p.frames.Load()+p.sound.Load()+p.received.Load() != 0 {
			t.Fatal("unexpected activity on rejected session")
		}
		return
	case "watch":
		if p.received.Load() != 0 || p.sound.Load() != 0 || p.frames.Load() < 5 {
			t.Fatal("watch-only permissions were not enforced")
		}
		return
	case "timeout":
		if reason != "心跳超时，已释放键鼠并断开" || p.received.Load() != 1 || p.releases.Load() < 1 {
			t.Fatal("stalled client did not release")
		}
		return
	}
	if p.received.Load() != 2 || p.releases.Load() < 1 || p.frames.Load() < 15 || p.sound.Load() < 20 {
		t.Error("native client did not complete")
	}
}
