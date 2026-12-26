package link

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
	"time"
)

// LocalVideoCheck uses the same source as an approved session but opens no
// socket and discards each encoded frame immediately. There is no audio/input.
func LocalVideoCheck(ctx context.Context, source Media) string {
	ctx, stop := context.WithTimeout(ctx, 12*time.Second)
	defer stop()
	var key atomic.Bool
	key.Store(true)
	var info string
	var count int
	var first time.Time
	complete := errors.New("done")
	err := source.Video(ctx, Quality{1920, 1080, 60, 20000}, &key, nil, func(data []byte, _ time.Duration) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if len(data) == 0 {
			return nil
		}
		if count == 0 {
			first = time.Now()
		}
		count++
		if count >= 2 && time.Since(first) >= 4*time.Second {
			return complete
		}
		return nil
	}, func(s string) { info, _, _ = strings.Cut(s, "  |  ") })
	switch {
	case ctx.Err() == context.Canceled:
		return "已取消本机自检"
	case err == complete:
		return fmt.Sprintf("自检通过 · %d 帧 · %s", count, info)
	case ctx.Err() == context.DeadlineExceeded:
		return "自检超时，未获得连续的编码画面"
	case err != nil:
		return "自检失败 · " + err.Error()
	default:
		return "自检中断，未获得连续的编码画面"
	}
}
