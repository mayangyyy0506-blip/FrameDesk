//go:build windows && amd64

package client

import (
	"fmt"
	"math"
	"runtime"
	"syscall"
	"time"
	"unsafe"

	"framedesk/internal/link"
)

type dockEdge int

const (
	edgeRight dockEdge = iota
	edgeLeft
	edgeTop
	edgeBottom
)

type orbState struct {
	controlling bool
	canControl  bool
	relative    bool
	fillMode    bool
	privacy     bool
	fullScreen  bool
	canHear     bool
	muted       bool
	volume      float32
	quality     link.Quality
	nativeQ     link.Quality
	peerName    string
}

type orbActions struct {
	getState       func() orbState
	onDisconnect   func()
	onToggleInput  func()
	onToggleRel    func()
	onToggleMute   func()
	onSetVolume    func(v float32)
	onSetQuality   func(q link.Quality)
	onToggleFill   func()
	onTogglePriv   func()
	onToggleFull   func()
	onShortcut     func(codes ...int)
	onFocusCanvas  func()
}

type menuItem struct {
	rect   vRect
	label  string
	kind   string // "danger", "primary", "toggle", "action", "section", "vol"
	active bool
	onTap  func()
}

// floatingOrb manages a borderless topmost floating orb that docks half-hidden
// to any edge of the viewer window, pops out after 0.25s hover (anti-misclick),
// and opens a complete dark control panel when clicked.
type floatingOrb struct {
	inst       uintptr
	owner      uintptr
	orbHwnd    uintptr
	panelHwnd  uintptr
	orbProc    uintptr
	panelProc  uintptr
	actions    orbActions
	font       uintptr
	boldFont   uintptr
	smallFont  uintptr

	edge       dockEdge
	ratio      float64 // 0..1 position along docked edge
	docked     bool
	expanded   bool
	dragging   bool
	dragMoved  bool
	dragStartX int32
	dragStartY int32
	orbWinX    int32
	orbWinY    int32
	hoverSince time.Time
	leaveSince time.Time
	items      []menuItem
	volTrack   vRect
	hoverIdx   int
}

const (
	orbSizeFull   = 52
	orbPeekEdge   = 16
	orbHoverDelay = 250 * time.Millisecond
	orbHideDelay  = 550 * time.Millisecond
	panelW        = 286
	panelH        = 548
)

var (
	createRoundRectRgnW = gdi32.NewProc("CreateRoundRectRgn")
	setWindowRgnW       = user32.NewProc("SetWindowRgn")
	createPenW          = gdi32.NewProc("CreatePen")
	roundRectW          = gdi32.NewProc("RoundRect")
	ellipseW            = gdi32.NewProc("Ellipse")
	getCursorPosW       = user32.NewProc("GetCursorPos")
	setCaptureW         = user32.NewProc("SetCapture")
	releaseCaptureW     = user32.NewProc("ReleaseCapture")
	setForegroundWndW   = user32.NewProc("SetForegroundWindow")
	setFocusW           = user32.NewProc("SetFocus")
	clipCursorW         = user32.NewProc("ClipCursor")
	showCursorW         = user32.NewProc("ShowCursor")
	setCursorPosW       = user32.NewProc("SetCursorPos")
)

type vPoint struct{ x, y int32 }

func newFloatingOrb(inst, owner uintptr, actions orbActions) *floatingOrb {
	o := &floatingOrb{
		inst:     inst,
		owner:    owner,
		actions:  actions,
		edge:     edgeRight,
		ratio:    0.45,
		docked:   true,
		hoverIdx: -1,
	}
	o.font, _, _ = createFontW.Call(uintptr(^uint32(14)+1), 0, 0, 0, 500, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Microsoft YaHei UI"))))
	o.boldFont, _, _ = createFontW.Call(uintptr(^uint32(15)+1), 0, 0, 0, 700, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Microsoft YaHei UI"))))
	o.smallFont, _, _ = createFontW.Call(uintptr(^uint32(12)+1), 0, 0, 0, 500, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(vWide("Microsoft YaHei UI"))))

	o.orbProc = syscall.NewCallback(o.handleOrb)
	o.panelProc = syscall.NewCallback(o.handlePanel)

	cursor, _, _ := loadCursorW.Call(0, 32512)
	bg, _, _ := createSolidBrushW.Call(0x291d16)
	defer deleteObjectW.Call(bg)

	oc := vWndClass{callback: o.orbProc, module: inst, cursor: cursor, brush: 0, name: vWide("LuXianOrbWnd")}
	registerClassW.Call(uintptr(unsafe.Pointer(&oc)))
	pc := vWndClass{callback: o.panelProc, module: inst, cursor: cursor, brush: 0, name: vWide("LuXianOrbPanelWnd")}
	registerClassW.Call(uintptr(unsafe.Pointer(&pc)))

	const exStyle = 0x00000080 | 0x00000008 | 0x08000000 // WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE
	const popStyle = 0x80000000                           // WS_POPUP
	o.orbHwnd, _, _ = createWindowExW.Call(exStyle, uintptr(unsafe.Pointer(vWide("LuXianOrbWnd"))), 0, popStyle,
		0, 0, orbSizeFull, orbSizeFull, owner, 0, inst, 0)
	o.panelHwnd, _, _ = createWindowExW.Call(exStyle, uintptr(unsafe.Pointer(vWide("LuXianOrbPanelWnd"))), 0, popStyle,
		0, 0, panelW, panelH, owner, 0, inst, 0)

	if o.panelHwnd != 0 {
		rgn, _, _ := createRoundRectRgnW.Call(0, 0, panelW+1, panelH+1, 20, 20)
		setWindowRgnW.Call(o.panelHwnd, rgn, 1)
	}
	return o
}

func (o *floatingOrb) close() {
	if o == nil {
		return
	}
	if o.panelHwnd != 0 {
		destroyWindowW.Call(o.panelHwnd)
		o.panelHwnd = 0
	}
	if o.orbHwnd != 0 {
		destroyWindowW.Call(o.orbHwnd)
		o.orbHwnd = 0
	}
	if o.font != 0 {
		deleteObjectW.Call(o.font)
	}
	if o.boldFont != 0 {
		deleteObjectW.Call(o.boldFont)
	}
	if o.smallFont != 0 {
		deleteObjectW.Call(o.smallFont)
	}
	runtime.KeepAlive(o.orbProc)
	runtime.KeepAlive(o.panelProc)
}

func (o *floatingOrb) show(visible bool) {
	if o == nil || o.orbHwnd == 0 {
		return
	}
	if !visible {
		o.expanded = false
		showWindowW.Call(o.panelHwnd, 0)
		showWindowW.Call(o.orbHwnd, 0)
		return
	}
	o.reposition()
	showWindowW.Call(o.orbHwnd, 4) // SW_SHOWNOACTIVATE
	invalidateRectW.Call(o.orbHwnd, 0, 0)
}

func (o *floatingOrb) collapse() {
	if o == nil || !o.expanded {
		return
	}
	o.expanded = false
	showWindowW.Call(o.panelHwnd, 0)
	o.docked = true
	o.reposition()
	if o.actions.onFocusCanvas != nil {
		o.actions.onFocusCanvas()
	}
}

func (o *floatingOrb) refresh() {
	if o == nil {
		return
	}
	if o.orbHwnd != 0 {
		invalidateRectW.Call(o.orbHwnd, 0, 0)
	}
	if o.expanded && o.panelHwnd != 0 {
		o.rebuildItems()
		invalidateRectW.Call(o.panelHwnd, 0, 0)
	}
}

func (o *floatingOrb) ownerRect() vRect {
	var r vRect
	getWindowRectW.Call(o.owner, uintptr(unsafe.Pointer(&r)))
	return r
}

func (o *floatingOrb) reposition() {
	if o == nil || o.orbHwnd == 0 {
		return
	}
	or := o.ownerRect()
	ow := int(or.right - or.left)
	oh := int(or.bottom - or.top)
	if ow < 100 || oh < 100 {
		return
	}

	w, h := orbSizeFull, orbSizeFull
	var x, y int
	if o.docked && !o.expanded && !o.dragging {
		switch o.edge {
		case edgeRight:
			w, h = orbPeekEdge, 64
			x = int(or.right) - w
			y = int(or.top) + int(float64(oh-h)*o.ratio)
		case edgeLeft:
			w, h = orbPeekEdge, 64
			x = int(or.left)
			y = int(or.top) + int(float64(oh-h)*o.ratio)
		case edgeTop:
			w, h = 64, orbPeekEdge
			x = int(or.left) + int(float64(ow-w)*o.ratio)
			y = int(or.top)
		case edgeBottom:
			w, h = 64, orbPeekEdge
			x = int(or.left) + int(float64(ow-w)*o.ratio)
			y = int(or.bottom) - h
		}
	} else {
		margin := 12
		switch o.edge {
		case edgeRight:
			x = int(or.right) - w - margin
			y = int(or.top) + int(float64(oh-h)*o.ratio)
		case edgeLeft:
			x = int(or.left) + margin
			y = int(or.top) + int(float64(oh-h)*o.ratio)
		case edgeTop:
			x = int(or.left) + int(float64(ow-w)*o.ratio)
			y = int(or.top) + margin
		case edgeBottom:
			x = int(or.left) + int(float64(ow-w)*o.ratio)
			y = int(or.bottom) - h - margin
		}
	}
	x = max(int(or.left), min(x, int(or.right)-w))
	y = max(int(or.top), min(y, int(or.bottom)-h))
	o.orbWinX = int32(x)
	o.orbWinY = int32(y)

	rgn, _, _ := createRoundRectRgnW.Call(0, 0, uintptr(w+1), uintptr(h+1), uintptr(min(w, h)), uintptr(min(w, h)))
	setWindowRgnW.Call(o.orbHwnd, rgn, 1)
	setWindowPosW.Call(o.orbHwnd, ^uintptr(0), uintptr(x), uintptr(y), uintptr(w), uintptr(h), 0x0010|0x0040) // HWND_TOPMOST | SWP_NOACTIVATE | SWP_SHOWWINDOW
	invalidateRectW.Call(o.orbHwnd, 0, 0)

	if o.expanded && o.panelHwnd != 0 {
		px := x - panelW - 10
		py := y - panelH/2 + h/2
		if o.edge == edgeLeft {
			px = x + w + 10
		} else if o.edge == edgeTop {
			px = x + w/2 - panelW/2
			py = y + h + 10
		} else if o.edge == edgeBottom {
			px = x + w/2 - panelW/2
			py = y - panelH - 10
		}
		px = max(int(or.left)+10, min(px, int(or.right)-panelW-10))
		py = max(int(or.top)+10, min(py, int(or.bottom)-panelH-10))
		setWindowPosW.Call(o.panelHwnd, ^uintptr(0), uintptr(px), uintptr(py), panelW, panelH, 0x0010|0x0040)
		o.rebuildItems()
		invalidateRectW.Call(o.panelHwnd, 0, 0)
	}
}

func (o *floatingOrb) tick() {
	if o == nil || o.orbHwnd == 0 || o.dragging {
		return
	}
	var pt vPoint
	getCursorPosW.Call(uintptr(unsafe.Pointer(&pt)))
	var orbR, panR vRect
	getWindowRectW.Call(o.orbHwnd, uintptr(unsafe.Pointer(&orbR)))
	inOrb := pt.x >= orbR.left-6 && pt.x <= orbR.right+6 && pt.y >= orbR.top-6 && pt.y <= orbR.bottom+6
	inPanel := false
	if o.expanded {
		getWindowRectW.Call(o.panelHwnd, uintptr(unsafe.Pointer(&panR)))
		inPanel = pt.x >= panR.left-8 && pt.x <= panR.right+8 && pt.y >= panR.top-8 && pt.y <= panR.bottom+8
	}

	if o.docked && !o.expanded {
		if inOrb {
			o.leaveSince = time.Time{}
			if o.hoverSince.IsZero() {
				o.hoverSince = time.Now()
			} else if time.Since(o.hoverSince) >= orbHoverDelay {
				o.docked = false
				o.hoverSince = time.Time{}
				o.reposition()
			}
		} else {
			o.hoverSince = time.Time{}
		}
		return
	}

	if !o.docked && !o.expanded {
		if inOrb {
			o.leaveSince = time.Time{}
		} else {
			if o.leaveSince.IsZero() {
				o.leaveSince = time.Now()
			} else if time.Since(o.leaveSince) >= orbHideDelay {
				o.docked = true
				o.leaveSince = time.Time{}
				o.reposition()
			}
		}
		return
	}

	// Expanded panel: keep open while cursor is inside orb or panel.
	_ = inPanel
}

func (o *floatingOrb) snapToNearestEdge(cx, cy int32) {
	or := o.ownerRect()
	ow := float64(max(1, int(or.right-or.left)))
	oh := float64(max(1, int(or.bottom-or.top)))
	dLeft := math.Abs(float64(cx - or.left))
	dRight := math.Abs(float64(or.right - cx))
	dTop := math.Abs(float64(cy - or.top))
	dBottom := math.Abs(float64(or.bottom - cy))

	minD := dRight
	o.edge = edgeRight
	if dLeft < minD {
		minD = dLeft
		o.edge = edgeLeft
	}
	if dTop < minD {
		minD = dTop
		o.edge = edgeTop
	}
	if dBottom < minD {
		o.edge = edgeBottom
	}

	if o.edge == edgeLeft || o.edge == edgeRight {
		o.ratio = math.Min(0.92, math.Max(0.08, float64(cy-or.top)/oh))
	} else {
		o.ratio = math.Min(0.92, math.Max(0.08, float64(cx-or.left)/ow))
	}
}

func (o *floatingOrb) handleOrb(h uintptr, id uint32, wp, lp uintptr) uintptr {
	switch id {
	case 0x0201: // WM_LBUTTONDOWN
		o.dragging = true
		o.dragMoved = false
		var pt vPoint
		getCursorPosW.Call(uintptr(unsafe.Pointer(&pt)))
		o.dragStartX = pt.x
		o.dragStartY = pt.y
		if o.docked {
			o.docked = false
			o.reposition()
		}
		setCaptureW.Call(h)
		return 0
	case 0x0200: // WM_MOUSEMOVE
		if o.dragging {
			var pt vPoint
			getCursorPosW.Call(uintptr(unsafe.Pointer(&pt)))
			dx := pt.x - o.dragStartX
			dy := pt.y - o.dragStartY
			if dx*dx+dy*dy > 25 {
				o.dragMoved = true
				if o.expanded {
					o.expanded = false
					showWindowW.Call(o.panelHwnd, 0)
				}
			}
			if o.dragMoved {
				nx := int(o.orbWinX) + int(dx)
				ny := int(o.orbWinY) + int(dy)
				setWindowPosW.Call(o.orbHwnd, ^uintptr(0), uintptr(nx), uintptr(ny), orbSizeFull, orbSizeFull, 0x0010|0x0040)
			}
		}
		return 0
	case 0x0202: // WM_LBUTTONUP
		if o.dragging {
			releaseCaptureW.Call()
			o.dragging = false
			var pt vPoint
			getCursorPosW.Call(uintptr(unsafe.Pointer(&pt)))
			if o.dragMoved {
				o.snapToNearestEdge(pt.x, pt.y)
				o.docked = true
				o.reposition()
			} else {
				o.expanded = !o.expanded
				if o.expanded {
					o.docked = false
					o.reposition()
					showWindowW.Call(o.panelHwnd, 4) // SW_SHOWNOACTIVATE
				} else {
					showWindowW.Call(o.panelHwnd, 0)
					o.docked = true
					o.reposition()
					if o.actions.onFocusCanvas != nil {
						o.actions.onFocusCanvas()
					}
				}
			}
		}
		return 0
	case 0x000F: // WM_PAINT
		var ps vPaint
		dc, _, _ := beginPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
		var cr vRect
		getClientRectW.Call(h, uintptr(unsafe.Pointer(&cr)))
		st := o.actions.getState()
		// Dark navy background with blue ring (or amber ring when view-only)
		bgCol := uintptr(0x2d1f16)
		ringCol := uintptr(0xeb632b) // blue
		if !st.controlling {
			ringCol = 0x168af5 // amber when view-only
		}
		if o.docked && !o.expanded {
			bgCol = 0x3b2a1e
		}
		bgBr, _, _ := createSolidBrushW.Call(bgCol)
		ringPen, _, _ := createPenW.Call(0, 3, ringCol)
		fillRectW.Call(dc, uintptr(unsafe.Pointer(&cr)), bgBr)
		oldBr, _, _ := selectObjectW.Call(dc, bgBr)
		oldPen, _, _ := selectObjectW.Call(dc, ringPen)
		if o.docked && !o.expanded {
			roundRectW.Call(dc, 1, 1, uintptr(cr.right-1), uintptr(cr.bottom-1), 12, 12)
			barBr, _, _ := createSolidBrushW.Call(0xffffff)
			var handle vRect
			if o.edge == edgeLeft || o.edge == edgeRight {
				handle = vRect{cr.right/2 - 2, cr.bottom/2 - 14, cr.right/2 + 2, cr.bottom/2 + 14}
			} else {
				handle = vRect{cr.right/2 - 14, cr.bottom/2 - 2, cr.right/2 + 14, cr.bottom/2 + 2}
			}
			fillRectW.Call(dc, uintptr(unsafe.Pointer(&handle)), barBr)
			deleteObjectW.Call(barBr)
		} else {
			ellipseW.Call(dc, 2, 2, uintptr(cr.right-2), uintptr(cr.bottom-2))
			setBkModeW.Call(dc, 1)
			setTextColorW.Call(dc, 0xffffff)
			oldF, _, _ := selectObjectW.Call(dc, o.boldFont)
			label := "璐"
			if o.expanded {
				label = "×"
			}
			drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide(label))), ^uintptr(0), uintptr(unsafe.Pointer(&cr)), 0x25)
			selectObjectW.Call(dc, oldF)
		}
		selectObjectW.Call(dc, oldPen)
		selectObjectW.Call(dc, oldBr)
		deleteObjectW.Call(ringPen)
		deleteObjectW.Call(bgBr)
		endPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
		return 0
	default:
		r, _, _ := defWindowProcW.Call(h, uintptr(id), wp, lp)
		return r
	}
}

func (o *floatingOrb) rebuildItems() {
	st := o.actions.getState()
	o.items = o.items[:0]
	y := int32(14)
	add := func(h int32, label, kind string, active bool, fn func()) {
		o.items = append(o.items, menuItem{
			rect:   vRect{14, y, panelW - 14, y + h},
			label:  label,
			kind:   kind,
			active: active,
			onTap:  fn,
		})
		y += h + 6
	}
	addRow2 := func(h int32, l1 string, a1 bool, f1 func(), l2 string, a2 bool, f2 func()) {
		mid := int32(panelW / 2)
		o.items = append(o.items,
			menuItem{rect: vRect{14, y, mid - 3, y + h}, label: l1, kind: "toggle", active: a1, onTap: f1},
			menuItem{rect: vRect{mid + 3, y, panelW - 14, y + h}, label: l2, kind: "toggle", active: a2, onTap: f2},
		)
		y += h + 6
	}
	addRow3 := func(h int32, l1 string, a1 bool, f1 func(), l2 string, a2 bool, f2 func(), l3 string, a3 bool, f3 func()) {
		w := int32((panelW - 28 - 10) / 3)
		o.items = append(o.items,
			menuItem{rect: vRect{14, y, 14 + w, y + h}, label: l1, kind: "toggle", active: a1, onTap: f1},
			menuItem{rect: vRect{14 + w + 5, y, 14 + 2*w + 5, y + h}, label: l2, kind: "toggle", active: a2, onTap: f2},
			menuItem{rect: vRect{14 + 2*w + 10, y, panelW - 14, y + h}, label: l3, kind: "toggle", active: a3, onTap: f3},
		)
		y += h + 6
	}

	// 1. BIG RED DISCONNECT BUTTON AT TOP
	add(42, "结束远程（断开连接）", "danger", true, func() {
		o.collapse()
		if o.actions.onDisconnect != nil {
			o.actions.onDisconnect()
		}
	})

	// 2. Input control / View-only mode (100% manual)
	add(18, "键鼠控制（切画质绝不取消）", "section", false, nil)
	ctlLabel := "键鼠控制：已开启（点此切仅观看）"
	if !st.canControl {
		ctlLabel = "当前仅观看权限"
	} else if !st.controlling {
		ctlLabel = "仅观看模式（防误触 · 点此启用）"
	}
	add(34, ctlLabel, "toggle", st.controlling, func() {
		if o.actions.onToggleInput != nil {
			o.actions.onToggleInput()
		}
		o.refresh()
	})
	relLabel := "游戏相对鼠标：关（3D 视角可开启）"
	if st.relative {
		relLabel = "游戏相对鼠标：已锁定（Ctrl+Alt+Enter 释放）"
	}
	add(30, relLabel, "toggle", st.relative, func() {
		if o.actions.onToggleRel != nil {
			o.actions.onToggleRel()
		}
		o.collapse()
	})

	// 3. Audio controls (Mute + clickable volume bar)
	add(18, fmt.Sprintf("远端声音控制（%d%%）", int(math.Round(float64(st.volume)*100))), "section", false, nil)
	muteLabel := "声音已开（点击静音）"
	if st.muted {
		muteLabel = "已静音（点击恢复）"
	}
	add(30, muteLabel, "toggle", !st.muted, func() {
		if o.actions.onToggleMute != nil {
			o.actions.onToggleMute()
		}
		o.refresh()
	})
	o.volTrack = vRect{14, y, panelW - 14, y + 22}
	o.items = append(o.items, menuItem{rect: o.volTrack, kind: "vol"})
	y += 28

	// 4. Quality & Resolution (never cancels control) + 120fps ultra-smooth preset
	add(18, "画质与帧率（实时切换不掉鼠标）", "section", false, nil)
	qNative := st.nativeQ
	q120 := link.Quality{Width: qNative.Width, Height: qNative.Height, FPS: 120, Kbps: max(45000, qNative.Kbps)}
	q2k := link.Quality{Width: 2560, Height: 1440, FPS: 60, Kbps: 36000}
	q1080 := link.Quality{Width: 1920, Height: 1080, FPS: 60, Kbps: 22000}
	q4k := link.Quality{Width: 3840, Height: 2160, FPS: 60, Kbps: 48000}
	qFast := link.Quality{Width: 1280, Height: 720, FPS: 60, Kbps: 8000}
	addRow3(30,
		"原生 60帧", st.quality == qNative, func() { o.actions.onSetQuality(qNative); o.refresh() },
		"120帧 丝滑", st.quality == q120, func() { o.actions.onSetQuality(q120); o.refresh() },
		"4K 超清", st.quality == q4k, func() { o.actions.onSetQuality(q4k); o.refresh() },
	)
	addRow3(30,
		"2K 60帧", st.quality == q2k, func() { o.actions.onSetQuality(q2k); o.refresh() },
		"1080p", st.quality == q1080, func() { o.actions.onSetQuality(q1080); o.refresh() },
		"720p流畅", st.quality == qFast, func() { o.actions.onSetQuality(qFast); o.refresh() },
	)

	// 5. Display & Privacy
	add(18, "画面适配与隐私", "section", false, nil)
	fitLabel := "等比清晰（无拉伸）"
	if st.fillMode {
		fitLabel = "铺满无黑边"
	}
	privLabel := "隐私息屏：关"
	if st.privacy {
		privLabel = "隐私息屏：已开启"
	}
	addRow2(30,
		fitLabel, !st.fillMode, func() { o.actions.onToggleFill(); o.refresh() },
		privLabel, st.privacy, func() { o.actions.onTogglePriv(); o.refresh() },
	)
	fullLabel := "进入全屏（Ctrl+Alt+F）"
	if st.fullScreen {
		fullLabel = "退出全屏（Ctrl+Alt+F）"
	}
	add(30, fullLabel, "action", false, func() { o.actions.onToggleFull(); o.refresh() })

	// 6. Shortcuts
	add(18, "常用快捷键", "section", false, nil)
	addRow3(30,
		"Alt+Tab", false, func() { o.actions.onShortcut(0x38, 0x0f); o.collapse() },
		"Win 键", false, func() { o.actions.onShortcut(0x15b); o.collapse() },
		"任务管理", false, func() { o.actions.onShortcut(0x1d, 0x2a, 0x01); o.collapse() },
	)
}

func (o *floatingOrb) handlePanel(h uintptr, id uint32, wp, lp uintptr) uintptr {
	switch id {
	case 0x0200: // WM_MOUSEMOVE
		px := int32(int16(lp & 0xffff))
		py := int32(int16((lp >> 16) & 0xffff))
		next := -1
		for i, it := range o.items {
			if it.kind != "section" && px >= it.rect.left && px <= it.rect.right && py >= it.rect.top && py <= it.rect.bottom {
				next = i
				break
			}
		}
		if next != o.hoverIdx {
			o.hoverIdx = next
			invalidateRectW.Call(h, 0, 0)
		}
		return 0
	case 0x0201: // WM_LBUTTONDOWN
		px := int32(int16(lp & 0xffff))
		py := int32(int16((lp >> 16) & 0xffff))
		for _, it := range o.items {
			if px >= it.rect.left && px <= it.rect.right && py >= it.rect.top && py <= it.rect.bottom {
				if it.kind == "vol" {
					v := float32(px-it.rect.left) / float32(max(1, int(it.rect.right-it.rect.left)))
					if o.actions.onSetVolume != nil {
						o.actions.onSetVolume(v)
					}
					o.refresh()
					return 0
				}
				if it.onTap != nil {
					it.onTap()
					return 0
				}
			}
		}
		return 0
	case 0x000F: // WM_PAINT
		var ps vPaint
		dc, _, _ := beginPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
		var cr vRect
		getClientRectW.Call(h, uintptr(unsafe.Pointer(&cr)))
		bgBr, _, _ := createSolidBrushW.Call(0x261b14)
		borderPen, _, _ := createPenW.Call(0, 1, 0x524032)
		fillRectW.Call(dc, uintptr(unsafe.Pointer(&cr)), bgBr)
		oldPen, _, _ := selectObjectW.Call(dc, borderPen)
		oldBr, _, _ := selectObjectW.Call(dc, bgBr)
		roundRectW.Call(dc, 0, 0, uintptr(cr.right), uintptr(cr.bottom), 20, 20)
		selectObjectW.Call(dc, oldPen)
		selectObjectW.Call(dc, oldBr)
		deleteObjectW.Call(borderPen)
		deleteObjectW.Call(bgBr)

		setBkModeW.Call(dc, 1)
		st := o.actions.getState()
		for idx, it := range o.items {
			switch it.kind {
			case "section":
				oldF, _, _ := selectObjectW.Call(dc, o.smallFont)
				setTextColorW.Call(dc, 0xb8a898)
				r := it.rect
				drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide(it.label))), ^uintptr(0), uintptr(unsafe.Pointer(&r)), 0x24)
				selectObjectW.Call(dc, oldF)
			case "vol":
				tr := it.rect
				track := vRect{tr.left, tr.top + 7, tr.right, tr.bottom - 7}
				trBr, _, _ := createSolidBrushW.Call(0x46362b)
				fillRectW.Call(dc, uintptr(unsafe.Pointer(&track)), trBr)
				deleteObjectW.Call(trBr)
				vol := st.volume
				if st.muted {
					vol = 0
				}
				fw := int32(float32(track.right-track.left) * vol)
				fillR := vRect{track.left, track.top, track.left + fw, track.bottom}
				flBr, _, _ := createSolidBrushW.Call(0xeb632b)
				fillRectW.Call(dc, uintptr(unsafe.Pointer(&fillR)), flBr)
				deleteObjectW.Call(flBr)
				knobX := track.left + fw
				knBr, _, _ := createSolidBrushW.Call(0xffffff)
				knPen, _, _ := createPenW.Call(0, 1, 0xeb632b)
				op, _, _ := selectObjectW.Call(dc, knPen)
				ob, _, _ := selectObjectW.Call(dc, knBr)
				ellipseW.Call(dc, uintptr(knobX-7), uintptr(tr.top+4), uintptr(knobX+7), uintptr(tr.bottom-4))
				selectObjectW.Call(dc, op)
				selectObjectW.Call(dc, ob)
				deleteObjectW.Call(knPen)
				deleteObjectW.Call(knBr)
			default:
				col := uintptr(0x3a2b21)
				if it.kind == "danger" {
					col = 0x2626dc // bold red
					if idx == o.hoverIdx {
						col = 0x1c1cb9
					}
				} else if it.active {
					col = 0xeb632b // bold blue
					if idx == o.hoverIdx {
						col = 0xd84e1d
					}
				} else if idx == o.hoverIdx {
					col = 0x4c3a2d
				}
				br, _, _ := createSolidBrushW.Call(col)
				pen, _, _ := createPenW.Call(0, 1, col)
				op, _, _ := selectObjectW.Call(dc, pen)
				ob, _, _ := selectObjectW.Call(dc, br)
				roundRectW.Call(dc, uintptr(it.rect.left), uintptr(it.rect.top), uintptr(it.rect.right), uintptr(it.rect.bottom), 10, 10)
				selectObjectW.Call(dc, op)
				selectObjectW.Call(dc, ob)
				deleteObjectW.Call(pen)
				deleteObjectW.Call(br)

				f := o.font
				if it.kind == "danger" {
					f = o.boldFont
				}
				oldF, _, _ := selectObjectW.Call(dc, f)
				setTextColorW.Call(dc, 0xffffff)
				r := it.rect
				drawTextW.Call(dc, uintptr(unsafe.Pointer(vWide(it.label))), ^uintptr(0), uintptr(unsafe.Pointer(&r)), 0x25)
				selectObjectW.Call(dc, oldF)
			}
		}
		endPaintW.Call(h, uintptr(unsafe.Pointer(&ps)))
		return 0
	default:
		r, _, _ := defWindowProcW.Call(h, uintptr(id), wp, lp)
		return r
	}
}
