package client

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"
	"time"

	"framedesk/internal/display"
	"framedesk/internal/link"
	"framedesk/internal/trust"
)

// Use the actual pair, ICE, control and RTP paths, without changing the test
// machine's physical displays or passing input to its desktop.
type testScreen struct {
	prepared, curtained, restored atomic.Int32
	early                         atomic.Bool
	captureStarted                atomic.Bool
}

func (*testScreen) RecoverPending() {}
func (*testScreen) Close()          {}
func (d *testScreen) Prepare(w, h int, privacy bool) display.AdaptResult {
	d.prepared.Add(1)
	if privacy {
		d.early.Store(true)
	}
	return display.AdaptResult{Width: w, Height: h, ExactAspect: true}
}
func (d *testScreen) SetPrivacy(enabled bool) (bool, string) {
	if enabled {
		if !d.captureStarted.Load() {
			d.early.Store(true)
		}
		d.curtained.Add(1)
	}
	return enabled, ""
}
func (d *testScreen) Restore() { d.restored.Add(1) }

type startupProbe struct {
	winProbe
	screen   *testScreen
	fail     bool
	attempts atomic.Int32
}

func (p *startupProbe) Video(ctx context.Context, q link.Quality, force, cursor *atomic.Bool, send func([]byte, time.Duration) error, notify func(string)) error {
	p.attempts.Add(1)
	if p.fail || q.Width > 1280 || q.Height > 720 || q.FPS > 30 || q.Kbps > 6000 {
		return errors.New("unsupported encoder profile")
	}
	p.screen.captureStarted.Store(true)
	return p.winProbe.Video(ctx, q, force, cursor, send, notify)
}

func TestWindowsDisplayStartup(t *testing.T) {
	for _, fail := range []bool{false, true} {
		name := "compatible_profile"
		if fail {
			name = "failed_capture"
		}
		t.Run(name, func(t *testing.T) {
			a, e := trust.Open(t.TempDir())
			if e != nil {
				t.Fatal(e)
			}
			b, e := trust.Open(t.TempDir())
			if e != nil {
				t.Fatal(e)
			}
			screen := &testScreen{}
			probe := &startupProbe{screen: screen, fail: fail}
			stopped := make(chan string, 1)
			h, e := link.ListenLoopback(a, link.UI{
				Approve:      func(link.ApprovalRequest) link.ApprovalResult { return link.ApprovalResult{OK: true, Input: true} },
				SessionEnded: func(reason string) { stopped <- reason },
			}, probe, probe)
			if e != nil {
				t.Fatal(e)
			}
			h.SetDisplay(screen)
			go h.Serve()
			defer h.Stop()
			target, e := ParseInvite(h.OpenInvite(), "", true)
			if e != nil {
				t.Fatal(e)
			}
			live := make(chan struct{}, 1)
			var decoded atomic.Int32
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			start := time.Now()
			sess, e := Start(ctx, target, b, link.Quality{Width: 2560, Height: 1440, FPS: 60, Kbps: 25000}, 1920, 1080, SessionCallbacks{
				PresentFrame: func([]byte) (bool, error) { return decoded.Add(1) >= 3, nil },
				OnLive:       func(string, bool) { live <- struct{}{} },
			})
			if e != nil {
				t.Fatal(e)
			}
			if !fail {
				select {
				case <-live:
					if decoded.Load() < 3 {
						t.Fatal("declared live before presentation")
					}
					t.Log("pair to simulated presentation", time.Since(start))
					sess.Close("done")
				case reason := <-stopped:
					t.Fatal(reason)
				case <-ctx.Done():
					t.Fatal(ctx.Err())
				}
			}
			select {
			case <-stopped:
			case <-ctx.Done():
				t.Fatal("screen not restored")
			}
			if screen.early.Load() || screen.restored.Load() != 1 || screen.prepared.Load() != 1 || probe.attempts.Load() != 2 {
				t.Fatal("invalid capture/display sequence")
			}
			if fail && (screen.curtained.Load() != 0 || len(live) != 0) {
				t.Fatal("failed capture turned on curtain or went live")
			}
			if !fail && screen.curtained.Load() != 1 {
				t.Fatal("requested privacy missing")
			}
		})
	}
}
