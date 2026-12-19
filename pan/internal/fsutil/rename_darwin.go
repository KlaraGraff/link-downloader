package fsutil

import (
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

// 测试里替换，模拟不认防覆盖标志的文件系统。
var renameNoReplace = func(src, dst string) error {
	return unix.RenamexNp(src, dst, unix.RENAME_EXCL)
}

// macOS 和 iOS（GOOS=ios 也匹配 darwin）用 renamex_np(RENAME_EXCL) 原子防覆盖改名（APFS、HFS+）。
// exFAT、FAT 移动硬盘和一些网络盘不认这个标志，返回 ENOTSUP、EINVAL 或 ENOSYS：
// 这时和 Linux 一样，先确认目标不存在再普通改名。
func RenameNew(src, dst string) error {
	err := renameNoReplace(src, dst)
	if errors.Is(err, unix.EINVAL) || errors.Is(err, unix.ENOSYS) || errors.Is(err, unix.ENOTSUP) {
		if _, statErr := os.Lstat(dst); statErr == nil {
			err = unix.EEXIST
		} else if !os.IsNotExist(statErr) {
			return statErr
		} else {
			return os.Rename(src, dst)
		}
	}
	if err != nil {
		return &os.LinkError{Op: "rename", Old: src, New: dst, Err: err}
	}
	return nil
}
