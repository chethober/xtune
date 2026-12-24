package core

import (
	"runtime"
	"runtime/debug"
)

func init() { tuneMemory() }

// tuneMemory keeps the Go heap from growing to about twice the live data, which matters on
// Android where gomobile shares the app process. Desktop cores get a higher ceiling.
func tuneMemory() {
	debug.SetGCPercent(50)
	switch runtime.GOOS {
	case "android", "ios":
		debug.SetMemoryLimit(96 << 20)
	default:
		debug.SetMemoryLimit(256 << 20)
	}
}
