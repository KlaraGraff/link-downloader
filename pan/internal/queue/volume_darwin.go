package queue

import "golang.org/x/sys/unix"

// ExFAT、FAT 盘上没有固定的文件编号，系统每次装载时重新分配。
var idsDrift = func(path string) bool {
	var st unix.Statfs_t
	if unix.Statfs(path, &st) != nil {
		return false
	}
	name := unix.ByteSliceToString(st.Fstypename[:])
	return name == "exfat" || name == "msdos"
}
