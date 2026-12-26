package display

import (
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"strings"
)

// Mode represents a native display mode offered by a monitor driver.
type Mode struct {
	Width   int `json:"width"`
	Height  int `json:"height"`
	Refresh int `json:"refresh"`
	Bits    int `json:"bits"`
}

// SavedMonitor stores one attached monitor's original geometry for restoration.
type SavedMonitor struct {
	DeviceName string `json:"deviceName"`
	DeviceDesc string `json:"deviceDesc"`
	Primary    bool   `json:"primary"`
	PosX       int32  `json:"posX"`
	PosY       int32  `json:"posY"`
	Width      int    `json:"width"`
	Height     int    `json:"height"`
	Refresh    int    `json:"refresh"`
	Bits       int    `json:"bits"`
}

// SavedWindow stores a visible top-level window's original coordinates so it can
// be placed back onto its original monitor after restoring multi-screen topology.
type SavedWindow struct {
	HWND    uint64 `json:"hwnd"`
	ShowCmd uint32 `json:"showCmd"`
	Left    int32  `json:"left"`
	Top     int32  `json:"top"`
	Right   int32  `json:"right"`
	Bottom  int32  `json:"bottom"`
}

type Snapshot struct {
	Monitors []SavedMonitor `json:"monitors"`
	Windows  []SavedWindow  `json:"windows"`
}

// AdaptResult reports the active host display configuration to the controller.
type AdaptResult struct {
	Width             int
	Height            int
	ExactAspect       bool
	CoalescedDisplays int
	HasVirtualDisplay bool
	PrivacyActive     bool
	PrivacyNote       string
}

// Controller manages display coalescing, resolution adaptation, window recovery,
// and the zero-driver privacy curtain for the lifetime of a host session.
type Controller interface {
	RecoverPending()
	Prepare(targetW, targetH int, privacy bool) AdaptResult
	SetPrivacy(enabled bool) (active bool, note string)
	Restore()
	Close()
}

// SelectBestMode picks the best native mode for a target controller screen size.
// Tier 1: Exact aspect ratio match (within 1.5%), preferring crisp resolution near target and >= 60Hz.
// Tier 3 fallback: Closest aspect ratio among crisp modes (>= 1024x600), reporting exactAspect=false
// so the controller engages zero-black-bar fill mode.
func SelectBestMode(modes []Mode, targetW, targetH int) (best Mode, exactAspect bool, ok bool) {
	if len(modes) == 0 || targetW < 320 || targetH < 180 {
		return Mode{}, false, false
	}
	targetRatio := float64(targetW) / float64(targetH)
	targetPixels := float64(targetW * targetH)

	var exactCandidates []Mode
	for _, m := range modes {
		if m.Width < 800 || m.Height < 600 {
			continue
		}
		if m.Bits > 0 && m.Bits < 32 {
			continue
		}
		ratio := float64(m.Width) / float64(m.Height)
		if math.Abs(ratio-targetRatio)/targetRatio <= 0.015 {
			exactCandidates = append(exactCandidates, m)
		}
	}

	pick := func(pool []Mode) (Mode, bool) {
		if len(pool) == 0 {
			return Mode{}, false
		}
		bestScore := math.MaxFloat64
		var chosen Mode
		for _, m := range pool {
			ratio := float64(m.Width) / float64(m.Height)
			ratioErr := math.Abs(ratio-targetRatio) / targetRatio
			pixels := float64(m.Width * m.Height)
			// Prefer modes at or slightly above target resolution; penalize upscaling small modes heavily.
			scaleErr := math.Abs(math.Log(pixels / targetPixels))
			if m.Width < targetW && m.Height < targetH {
				scaleErr *= 1.35
			}
			hzPenalty := 0.0
			if m.Refresh > 0 && m.Refresh < 59 {
				hzPenalty = 0.25
			}
			score := ratioErr*12.0 + scaleErr + hzPenalty
			if score < bestScore || (math.Abs(score-bestScore) < 1e-6 && m.Refresh > chosen.Refresh) {
				bestScore = score
				chosen = m
			}
		}
		return chosen, true
	}

	if m, found := pick(exactCandidates); found {
		return m, true, true
	}
	var allCrisp []Mode
	for _, m := range modes {
		if m.Width >= 1024 && m.Height >= 600 && (m.Bits == 0 || m.Bits >= 32) {
			allCrisp = append(allCrisp, m)
		}
	}
	if len(allCrisp) == 0 {
		allCrisp = modes
	}
	m, found := pick(allCrisp)
	return m, false, found
}

// IsVirtualAdapterName detects common Windows IddCx / Virtual Display Drivers.
func IsVirtualAdapterName(desc string) bool {
	s := strings.ToLower(desc)
	for _, marker := range []string{"virtual display", "iddcx", "indirect display", "parsec", "sudomaker", "spacedesk", "mikethetech", "amyuni"} {
		if strings.Contains(s, marker) {
			return true
		}
	}
	return false
}

func snapshotPath(stateDir string) string {
	return filepath.Join(stateDir, "display-restore.json")
}

func SaveSnapshot(stateDir string, snap Snapshot) error {
	if stateDir == "" {
		return nil
	}
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return err
	}
	p := snapshotPath(stateDir)
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, raw, 0600); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

func LoadSnapshot(stateDir string) (Snapshot, bool) {
	if stateDir == "" {
		return Snapshot{}, false
	}
	raw, err := os.ReadFile(snapshotPath(stateDir))
	if err != nil {
		return Snapshot{}, false
	}
	var snap Snapshot
	if err := json.Unmarshal(raw, &snap); err != nil || len(snap.Monitors) == 0 {
		return Snapshot{}, false
	}
	return snap, true
}

func ClearSnapshot(stateDir string) {
	if stateDir == "" {
		return
	}
	_ = os.Remove(snapshotPath(stateDir))
}
