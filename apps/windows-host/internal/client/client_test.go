package client

import (
	"math"
	"testing"
)

func TestParseInviteAndPointerMapping(t *testing.T) {
	inv, err := ParseInvite("192.168.1.10#a0123b4567c89abdef01", "", false)
	if err != nil || inv.Host != "192.168.1.10" || inv.Port != 47988 || inv.Pin != "a0123b4567c89abdef01" {
		t.Fatalf("unexpected invite: %+v err=%v", inv, err)
	}
	if _, err := ParseInvite("8.8.8.8", "a0123b4567c89abdef01", false); err == nil {
		t.Fatal("accepted public ip in LAN parser")
	}
	// Fit mode (16:9 frame inside 16:10 canvas 1440x900 -> fitted video is 1440x810, y=45..855)
	u, v, ok := PointerPosition(0, 45, 1440, 900, 1920, 1080, false, false)
	if !ok || math.Abs(u) > 1e-6 || math.Abs(v) > 1e-6 {
		t.Fatalf("fit top-left wrong: %f %f %v", u, v, ok)
	}
	if _, _, ok := PointerPosition(720, 10, 1440, 900, 1920, 1080, false, false); ok {
		t.Fatal("fit accepted black bar pixel")
	}
	// Fill mode (16:9 frame inside 16:10 canvas 1440x900 -> zero black bars, v spans 0..1 cleanly)
	u, v, ok = PointerPosition(720, 0, 1440, 900, 1920, 1080, false, true)
	if !ok || math.Abs(u-0.5) > 1e-6 || math.Abs(v) > 1e-6 {
		t.Fatalf("fill top-center wrong: %f %f %v", u, v, ok)
	}
	u, v, ok = PointerPosition(0, 900, 1440, 900, 1920, 1080, false, true)
	if !ok || u <= 0.04 || u >= 0.06 || math.Abs(v-1) > 1e-6 {
		t.Fatalf("fill bottom-left wrong: %f %f %v", u, v, ok)
	}
}
