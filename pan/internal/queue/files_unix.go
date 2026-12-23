//go:build !windows

package queue

import (
	"fmt"
	"os"
	"strings"
	"syscall"
)

var fileID = func(_ *os.File, st os.FileInfo) string {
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

// remounted 判断编号对不上是不是因为硬盘重新接过：设备号变了，或者这种盘会换编号。
func remounted(path, saved, now string) bool {
	a, _, ok := strings.Cut(saved, ":")
	b, _, _ := strings.Cut(now, ":")
	return ok && saved != now && (a != b || idsDrift(path))
}
