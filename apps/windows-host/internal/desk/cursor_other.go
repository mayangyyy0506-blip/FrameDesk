//go:build !windows

package desk

func CurrentCursorShape() string  { return "arrow" }
func CursorResourceID(string) uintptr { return 32512 }
func ClipboardSequence() uint32   { return 0 }
func ReadClipboardText() string   { return "" }
func WriteClipboardText(string)   {}
func SetKeepAwake(bool)           {}
func ShowDesktop()                {}
