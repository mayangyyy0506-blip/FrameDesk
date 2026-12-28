package desk

// Minimal ISO/IEC 18004 QR Code encoder (Versions 1..5, EC Level L, Byte mode).
// Capacity up to 106 UTF-8 bytes — plenty for LAN HTTPS mobile invite URLs.

type qrSpec struct {
	ver, size, dataBytes, ecBytes, align int
}

var qrSpecs = []qrSpec{
	{1, 21, 19, 7, 0},
	{2, 25, 34, 10, 18},
	{3, 29, 55, 15, 22},
	{4, 33, 80, 20, 26},
	{5, 37, 108, 26, 30},
}

// EncodeQR returns a square matrix (size x size) where true means dark module.
// Returns nil if data exceeds Version 5-L capacity (106 bytes).
func EncodeQR(text string) [][]bool {
	raw := []byte(text)
	var sp qrSpec
	found := false
	for _, s := range qrSpecs {
		// 4-bit mode (0100) + 8-bit length + 8*len(raw) bits
		if len(raw)+2 <= s.dataBytes {
			sp = s
			found = true
			break
		}
	}
	if !found {
		return nil
	}

	// Build bit stream: Byte mode (0100), 8-bit count, payload, terminator, pad bytes.
	var bits []bool
	pushBits := func(val, count int) {
		for i := count - 1; i >= 0; i-- {
			bits = append(bits, ((val>>i)&1) != 0)
		}
	}
	pushBits(0b0100, 4)
	pushBits(len(raw), 8)
	for _, b := range raw {
		pushBits(int(b), 8)
	}
	capBits := sp.dataBytes * 8
	for i := 0; i < 4 && len(bits) < capBits; i++ {
		bits = append(bits, false)
	}
	for len(bits)%8 != 0 {
		bits = append(bits, false)
	}
	data := make([]byte, 0, sp.dataBytes)
	for i := 0; i < len(bits); i += 8 {
		var b byte
		for j := 0; j < 8; j++ {
			b <<= 1
			if bits[i+j] {
				b |= 1
			}
		}
		data = append(data, b)
	}
	for pad := 0; len(data) < sp.dataBytes; pad++ {
		if pad%2 == 0 {
			data = append(data, 0xEC)
		} else {
			data = append(data, 0x11)
		}
	}

	ec := qrReedSolomon(data, sp.ecBytes)
	codewords := append(data, ec...)

	n := sp.size
	mod := make([][]bool, n)
	fn := make([][]bool, n)
	for i := range mod {
		mod[i] = make([]bool, n)
		fn[i] = make([]bool, n)
	}
	setFn := func(r, c int, dark bool) {
		if r >= 0 && r < n && c >= 0 && c < n {
			mod[r][c] = dark
			fn[r][c] = true
		}
	}
	drawFinder := func(r0, c0 int) {
		for dr := -1; dr <= 7; dr++ {
			for dc := -1; dc <= 7; dc++ {
				r, c := r0+dr, c0+dc
				if r < 0 || r >= n || c < 0 || c >= n {
					continue
				}
				dark := false
				if dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6 {
					if dr == 0 || dr == 6 || dc == 0 || dc == 6 || (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4) {
						dark = true
					}
				}
				setFn(r, c, dark)
			}
		}
	}
	drawFinder(0, 0)
	drawFinder(0, n-7)
	drawFinder(n-7, 0)

	if sp.align > 0 {
		a := sp.align
		for dr := -2; dr <= 2; dr++ {
			for dc := -2; dc <= 2; dc++ {
				dark := dr == -2 || dr == 2 || dc == -2 || dc == 2 || (dr == 0 && dc == 0)
				setFn(a+dr, a+dc, dark)
			}
		}
	}
	for i := 8; i < n-8; i++ {
		setFn(6, i, i%2 == 0)
		setFn(i, 6, i%2 == 0)
	}
	setFn(n-8, 8, true) // Dark module
	// Reserve format info cells
	for i := 0; i <= 8; i++ {
		if !fn[8][i] {
			fn[8][i] = true
		}
		if !fn[i][8] {
			fn[i][8] = true
		}
	}
	for i := n - 8; i < n; i++ {
		fn[8][i] = true
		fn[i][8] = true
	}

	// Place codewords in standard zigzag columns right-to-left.
	bitIdx := 0
	totalBits := len(codewords) * 8
	up := true
	for right := n - 1; right >= 1; right -= 2 {
		if right == 6 {
			right = 5
		}
		for step := 0; step < n; step++ {
			r := step
			if up {
				r = n - 1 - step
			}
			for dx := 0; dx < 2; dx++ {
				c := right - dx
				if !fn[r][c] {
					dark := false
					if bitIdx < totalBits {
						dark = ((codewords[bitIdx>>3] >> uint(7-(bitIdx&7))) & 1) != 0
						bitIdx++
					}
					mod[r][c] = dark
				}
			}
		}
		up = !up
	}

	// Pick best mask (0..7) by simple penalty score.
	bestMask := 0
	bestScore := 1 << 30
	var bestGrid [][]bool
	for mask := 0; mask < 8; mask++ {
		g := make([][]bool, n)
		for r := 0; r < n; r++ {
			g[r] = make([]bool, n)
			for c := 0; c < n; c++ {
				v := mod[r][c]
				if !fn[r][c] && qrMaskBit(mask, r, c) {
					v = !v
				}
				g[r][c] = v
			}
		}
		qrWriteFormat(g, mask)
		sc := qrPenalty(g)
		if sc < bestScore {
			bestScore = sc
			bestMask = mask
			bestGrid = g
		}
	}
	_ = bestMask
	return bestGrid
}

func qrMaskBit(mask, r, c int) bool {
	switch mask {
	case 0:
		return (r+c)%2 == 0
	case 1:
		return r%2 == 0
	case 2:
		return c%3 == 0
	case 3:
		return (r+c)%3 == 0
	case 4:
		return (r/2+c/3)%2 == 0
	case 5:
		return (r*c)%2+(r*c)%3 == 0
	case 6:
		return ((r*c)%2+(r*c)%3)%2 == 0
	default:
		return ((r+c)%2+(r*c)%3)%2 == 0
	}
}

func qrWriteFormat(g [][]bool, mask int) {
	// EC Level L = 01 (2 bits) + 3-bit mask -> 5-bit data
	data := (0b01 << 3) | mask
	rem := data << 10
	for i := 14; i >= 10; i-- {
		if (rem>>uint(i))&1 != 0 {
			rem ^= 0x537 << uint(i-10)
		}
	}
	bits := ((data << 10) | rem) ^ 0x5412
	n := len(g)
	bit := func(i int) bool { return ((bits >> uint(i)) & 1) != 0 }

	// Copy 1: around top-left finder
	for i := 0; i <= 5; i++ {
		g[8][i] = bit(14 - i)
	}
	g[8][7] = bit(8)
	g[8][8] = bit(7)
	g[7][8] = bit(6)
	for i := 0; i <= 5; i++ {
		g[5-i][8] = bit(5 - i)
	}
	// Copy 2: bottom-left & top-right
	for i := 0; i < 7; i++ {
		g[n-1-i][8] = bit(14 - i)
	}
	for i := 0; i < 8; i++ {
		g[8][n-8+i] = bit(7 - i)
	}
}

func qrPenalty(g [][]bool) int {
	n := len(g)
	score := 0
	// Horizontal and vertical runs
	for r := 0; r < n; r++ {
		runH, runV := 1, 1
		for c := 1; c < n; c++ {
			if g[r][c] == g[r][c-1] {
				runH++
				if runH == 5 {
					score += 3
				} else if runH > 5 {
					score++
				}
			} else {
				runH = 1
			}
			if g[c][r] == g[c-1][r] {
				runV++
				if runV == 5 {
					score += 3
				} else if runV > 5 {
					score++
				}
			} else {
				runV = 1
			}
		}
	}
	// 2x2 blocks
	for r := 0; r < n-1; r++ {
		for c := 0; c < n-1; c++ {
			v := g[r][c]
			if v == g[r][c+1] && v == g[r+1][c] && v == g[r+1][c+1] {
				score += 3
			}
		}
	}
	return score
}

func qrGFMul(a, b byte) byte {
	var p byte
	for i := 0; i < 8; i++ {
		if (b & 1) != 0 {
			p ^= a
		}
		hi := (a & 0x80) != 0
		a <<= 1
		if hi {
			a ^= 0x1d
		}
		b >>= 1
	}
	return p
}

func qrReedSolomon(data []byte, ecLen int) []byte {
	gen := []byte{1}
	root := byte(1)
	for i := 0; i < ecLen; i++ {
		next := make([]byte, len(gen)+1)
		for j, c := range gen {
			next[j] ^= c
			next[j+1] ^= qrGFMul(c, root)
		}
		gen = next
		root = qrGFMul(root, 2)
	}
	rem := make([]byte, ecLen)
	for _, b := range data {
		factor := b ^ rem[0]
		copy(rem, rem[1:])
		rem[ecLen-1] = 0
		for i := 0; i < ecLen; i++ {
			rem[i] ^= qrGFMul(gen[i+1], factor)
		}
	}
	return rem
}
