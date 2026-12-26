//go:build !windows

package trust

func protectBytes(plain []byte) ([]byte, error)   { return append([]byte(nil), plain...), nil }
func unprotectBytes(cipher []byte) ([]byte, error) { return append([]byte(nil), cipher...), nil }
