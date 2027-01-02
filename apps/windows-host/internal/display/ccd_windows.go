//go:build windows && amd64

package display

import (
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	getDisplayConfigBufferSizes = user32.NewProc("GetDisplayConfigBufferSizes")
	queryDisplayConfig          = user32.NewProc("QueryDisplayConfig")
	setDisplayConfig            = user32.NewProc("SetDisplayConfig")
)

const (
	qdcOnlyActivePaths           = 0x00000002
	sdcApply                     = 0x00000080
	sdcUseSuppliedDisplayConfig  = 0x00000020
	sdcSaveToDatabase            = 0x00000200
	sdcAllowChanges              = 0x00000400
	displayConfigPathInfoSize    = 72
	displayConfigModeInfoSize    = 64
	ccdMagic                     = "LXCD"
	ccdFileName                  = "saved-display-layout.ccd"
)

type ccdSnapshot struct {
	PathCount uint32
	ModeCount uint32
	Paths     []byte
	Modes     []byte
}

func ccdFilePath(stateDir string) string {
	return filepath.Join(stateDir, ccdFileName)
}

func captureCCDSnapshot() (*ccdSnapshot, error) {
	for attempt := 0; attempt < 3; attempt++ {
		var pathCount, modeCount uint32
		r, _, _ := getDisplayConfigBufferSizes.Call(
			uintptr(qdcOnlyActivePaths),
			uintptr(unsafe.Pointer(&pathCount)),
			uintptr(unsafe.Pointer(&modeCount)),
		)
		if r != 0 {
			return nil, errors.New("无法读取 Windows 显示器配置大小")
		}
		if pathCount == 0 || modeCount == 0 {
			return nil, errors.New("未检测到活跃显示器")
		}
		paths := make([]byte, int(pathCount)*displayConfigPathInfoSize)
		modes := make([]byte, int(modeCount)*displayConfigModeInfoSize)
		r, _, _ = queryDisplayConfig.Call(
			uintptr(qdcOnlyActivePaths),
			uintptr(unsafe.Pointer(&pathCount)),
			uintptr(unsafe.Pointer(&paths[0])),
			uintptr(unsafe.Pointer(&modeCount)),
			uintptr(unsafe.Pointer(&modes[0])),
			0,
		)
		if r == 0 {
			paths = paths[:int(pathCount)*displayConfigPathInfoSize]
			modes = modes[:int(modeCount)*displayConfigModeInfoSize]
			return &ccdSnapshot{
				PathCount: pathCount,
				ModeCount: modeCount,
				Paths:     paths,
				Modes:     modes,
			}, nil
		}
		// ERROR_INSUFFICIENT_BUFFER (122): topology changed between calls, retry.
		if r != 122 {
			return nil, errors.New("无法读取 Windows 显示器拓扑")
		}
	}
	return nil, errors.New("显示器拓扑正在变化，请稍后重试")
}

func applyCCDSnapshot(s *ccdSnapshot) error {
	if s == nil || s.PathCount == 0 || s.ModeCount == 0 {
		return errors.New("显示器快照无效")
	}
	expectedPaths := int(s.PathCount) * displayConfigPathInfoSize
	expectedModes := int(s.ModeCount) * displayConfigModeInfoSize
	if len(s.Paths) != expectedPaths || len(s.Modes) != expectedModes {
		return errors.New("显示器快照已损坏")
	}
	flags := uintptr(sdcApply | sdcUseSuppliedDisplayConfig | sdcSaveToDatabase | sdcAllowChanges)
	r, _, _ := setDisplayConfig.Call(
		uintptr(s.PathCount),
		uintptr(unsafe.Pointer(&s.Paths[0])),
		uintptr(s.ModeCount),
		uintptr(unsafe.Pointer(&s.Modes[0])),
		flags,
	)
	if r != 0 {
		return errors.New("Windows 拒绝应用已保存的屏幕布局")
	}
	return nil
}

func saveCCDFile(stateDir string, s *ccdSnapshot) error {
	if stateDir == "" || s == nil {
		return errors.New("状态目录无效")
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return err
	}
	buf := make([]byte, 12+len(s.Paths)+len(s.Modes))
	copy(buf[0:4], ccdMagic)
	binary.LittleEndian.PutUint32(buf[4:8], s.PathCount)
	binary.LittleEndian.PutUint32(buf[8:12], s.ModeCount)
	copy(buf[12:12+len(s.Paths)], s.Paths)
	copy(buf[12+len(s.Paths):], s.Modes)
	target := ccdFilePath(stateDir)
	tmp := target + ".tmp"
	if err := os.WriteFile(tmp, buf, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, target)
}

func loadCCDFile(stateDir string) (*ccdSnapshot, error) {
	if stateDir == "" {
		return nil, errors.New("状态目录无效")
	}
	buf, err := os.ReadFile(ccdFilePath(stateDir))
	if err != nil {
		return nil, errors.New("尚未记录屏幕布局，请先右键图标点击「记住当前屏幕布局」")
	}
	if len(buf) < 12 || string(buf[0:4]) != ccdMagic {
		return nil, errors.New("已记录的屏幕布局文件无效")
	}
	pathCount := binary.LittleEndian.Uint32(buf[4:8])
	modeCount := binary.LittleEndian.Uint32(buf[8:12])
	pathBytes := int(pathCount) * displayConfigPathInfoSize
	modeBytes := int(modeCount) * displayConfigModeInfoSize
	if pathCount == 0 || modeCount == 0 || len(buf) != 12+pathBytes+modeBytes {
		return nil, errors.New("已记录的屏幕布局数据不完整")
	}
	return &ccdSnapshot{
		PathCount: pathCount,
		ModeCount: modeCount,
		Paths:     append([]byte(nil), buf[12:12+pathBytes]...),
		Modes:     append([]byte(nil), buf[12+pathBytes:]...),
	}, nil
}

// SaveCurrentLayout persists the exact live Windows CCD display topology (including clone/duplicate
// groups, primary monitor, active/inactive displays, positions, resolutions, and refresh rates).
func SaveCurrentLayout(stateDir string) error {
	s, err := captureCCDSnapshot()
	if err != nil {
		return err
	}
	return saveCCDFile(stateDir, s)
}

// HasSavedLayout reports whether a saved CCD display layout file exists.
func HasSavedLayout(stateDir string) bool {
	if stateDir == "" {
		return false
	}
	_, err := os.Stat(ccdFilePath(stateDir))
	return err == nil
}

// RestoreSavedLayout restores the exact saved Windows CCD display topology in one atomic call.
func RestoreSavedLayout(stateDir string) error {
	s, err := loadCCDFile(stateDir)
	if err != nil {
		return err
	}
	return applyCCDSnapshot(s)
}

// Ensure compile check for windows package import usage.
var _ = windows.NewLazySystemDLL
