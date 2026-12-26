package display

import "testing"

func TestSelectBestModeExactAndFallback(t *testing.T) {
	modes := []Mode{
		{Width: 1280, Height: 720, Refresh: 60, Bits: 32},
		{Width: 1920, Height: 1080, Refresh: 60, Bits: 32},
		{Width: 1920, Height: 1200, Refresh: 60, Bits: 32},
		{Width: 2560, Height: 1440, Refresh: 144, Bits: 32},
		{Width: 2560, Height: 1600, Refresh: 60, Bits: 32},
	}
	// 16:10 MacBook Air logical 1470x919 (ratio 1.5995) -> prefers exact 16:10 mode!
	m, exact, ok := SelectBestMode(modes, 1470, 919)
	if !ok || !exact || m.Width != 1920 || m.Height != 1200 {
		t.Fatalf("expected 1920x1200 exact 16:10, got %+v exact=%v ok=%v", m, exact, ok)
	}
	// High-res 16:10 2560x1600 target -> picks 2560x1600!
	m, exact, ok = SelectBestMode(modes, 2560, 1600)
	if !ok || !exact || m.Width != 2560 || m.Height != 1600 {
		t.Fatalf("expected 2560x1600 exact, got %+v exact=%v ok=%v", m, exact, ok)
	}
	// Monitor with ONLY 16:9 modes -> exact=false fallback picks crisp 16:9 closest to target.
	only16x9 := []Mode{
		{Width: 1280, Height: 720, Refresh: 60, Bits: 32},
		{Width: 1920, Height: 1080, Refresh: 60, Bits: 32},
		{Width: 2560, Height: 1440, Refresh: 60, Bits: 32},
	}
	m, exact, ok = SelectBestMode(only16x9, 1470, 919)
	if !ok || exact || m.Width != 1920 || m.Height != 1080 {
		t.Fatalf("expected 1920x1080 fallback, got %+v exact=%v ok=%v", m, exact, ok)
	}
}

func TestSnapshotRoundTripAndVirtualDetection(t *testing.T) {
	dir := t.TempDir()
	snap := Snapshot{
		Monitors: []SavedMonitor{
			{DeviceName: `\\.\DISPLAY1`, Primary: true, Width: 2560, Height: 1440, Refresh: 144, Bits: 32},
			{DeviceName: `\\.\DISPLAY2`, PosX: 2560, PosY: 0, Width: 1920, Height: 1080, Refresh: 60, Bits: 32},
		},
		Windows: []SavedWindow{
			{HWND: 0x1234, ShowCmd: 1, Left: 2700, Top: 100, Right: 3700, Bottom: 800},
		},
	}
	if err := SaveSnapshot(dir, snap); err != nil {
		t.Fatal(err)
	}
	got, ok := LoadSnapshot(dir)
	if !ok || len(got.Monitors) != 2 || len(got.Windows) != 1 || got.Windows[0].Left != 2700 {
		t.Fatalf("snapshot mismatch: %+v ok=%v", got, ok)
	}
	ClearSnapshot(dir)
	if _, ok := LoadSnapshot(dir); ok {
		t.Fatal("snapshot not cleared")
	}
	if !IsVirtualAdapterName("Virtual Display Driver (IddCx)") || IsVirtualAdapterName("NVIDIA GeForce RTX 4090") {
		t.Fatal("virtual adapter detection wrong")
	}
}
