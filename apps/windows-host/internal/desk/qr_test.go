package desk

import (
	"image"
	"image/color"
	"image/png"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestEncodeQR(t *testing.T) {
	url := "https://192.168.100.255:47988/mobile#code=0123456789abcdef0123"
	checkInvite(t, url, 33)
	withRoom := url + "&room=0123456789abcdef"
	long := withRoom + "&relay=https%3A%2F%2Fexample.com%2Frelay"
	if qrInvite(long) != withRoom || qrInvite(withRoom) != withRoom {
		t.Fatal("QR lost room or code")
	}
	checkInvite(t, qrInvite(long), 37)
}
func checkInvite(t *testing.T, url string, size int) {
	grid := EncodeQR(url)
	if grid == nil {
		t.Fatal("EncodeQR returned nil for valid mobile URL")
	}
	n := len(grid)
	if n != size {
		t.Fatalf("unexpected QR dimensions for %d-byte payload, got %dx%d", len(url), n, n)
	}
	// Verify top-left finder outer border is dark
	for i := 0; i < 7; i++ {
		if !grid[0][i] || !grid[6][i] || !grid[i][0] || !grid[i][6] {
			t.Fatalf("finder pattern corrupted at %d", i)
		}
	}
	// Verify dark module at (n-8, 8)
	if !grid[n-8][8] {
		t.Fatal("missing mandatory dark module")
	}

	if runtime.GOOS == "darwin" {
		tmp := t.TempDir()
		pngPath := filepath.Join(tmp, "qr.png")
		quiet, scale := 4, 8
		sz := (n + quiet*2) * scale
		img := image.NewGray(image.Rect(0, 0, sz, sz))
		for y := 0; y < sz; y++ {
			for x := 0; x < sz; x++ {
				img.SetGray(x, y, color.Gray{Y: 255})
			}
		}
		for r := 0; r < n; r++ {
			for c := 0; c < n; c++ {
				if grid[r][c] {
					for dy := 0; dy < scale; dy++ {
						for dx := 0; dx < scale; dx++ {
							img.SetGray((c+quiet)*scale+dx, (r+quiet)*scale+dy, color.Gray{Y: 0})
						}
					}
				}
			}
		}
		f, err := os.Create(pngPath)
		if err != nil {
			t.Fatal(err)
		}
		if err := png.Encode(f, img); err != nil {
			f.Close()
			t.Fatal(err)
		}
		f.Close()
		swiftPath := filepath.Join(tmp, "dec.swift")
		swiftSrc := `import CoreImage
import Foundation
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let ci = CIImage(contentsOf: url)!
let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])!
let feats = det.features(in: ci) as? [CIQRCodeFeature] ?? []
print(feats.first?.messageString ?? "")
`
		if err := os.WriteFile(swiftPath, []byte(swiftSrc), 0600); err != nil {
			t.Fatal(err)
		}
		out, err := exec.Command("swift", swiftPath, pngPath).CombinedOutput()
		if err != nil {
			t.Fatalf("swift QR decode failed: %v (%s)", err, out)
		}
		got := strings.TrimSpace(string(out))
		if got != url {
			t.Fatalf("CoreImage QR decode mismatch:\ngot:  %q\nwant: %q", got, url)
		}
	}
}
