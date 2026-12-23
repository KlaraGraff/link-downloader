//go:build !windows

package queue

import (
	"fmt"
	"os"
	"strings"
	"syscall"
)

func fileID(_ *os.File, st os.FileInfo) string {
	data, ok := st.Sys().(*syscall.Stat_t)
	if !ok || data.Ino == 0 {
		return ""
	}
	return fmt.Sprintf("%x:%x", data.Dev, data.Ino)
}

// renumbered 判断两个编号是不是只有设备号不同。
func renumbered(saved, now string) bool {
	_, a, ok := strings.Cut(saved, ":")
	_, b, _ := strings.Cut(now, ":")
	return ok && saved != now && a == b
}
