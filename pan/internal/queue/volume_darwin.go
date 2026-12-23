package queue

import "golang.org/x/sys/unix"

// ExFAT、FAT 盘上没有存文件编号。刚建好就异常退出时，登记的还是空文件的临时编号，见 followFile。
var idsDrift = func(path string) bool {
	var st unix.Statfs_t
	if unix.Statfs(path, &st) != nil {
		return false
	}
	name := unix.ByteSliceToString(st.Fstypename[:])
	return name == "exfat" || name == "msdos"
}
