package fsutil

import (
	"io"
	"os"
	"path/filepath"
	"strings"
)

// AppleDouble 认出 macOS 在 ExFAT、FAT 等盘上给每个文件配的 “._文件名”（存扩展属性），返回它说明的文件名。
func AppleDouble(path string) (string, bool) {
	owner, ok := strings.CutPrefix(filepath.Base(path), "._")
	if st, err := os.Lstat(path); !ok || owner == "" || err != nil || !st.Mode().IsRegular() {
		return "", false
	}
	f, err := os.Open(path)
	if err != nil {
		return "", false
	}
	defer f.Close()
	head := make([]byte, 4)
	_, err = io.ReadFull(f, head)
	return owner, err == nil && string(head) == "\x00\x05\x16\x07"
}
