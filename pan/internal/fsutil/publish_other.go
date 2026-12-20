//go:build !darwin

package fsutil

import "os"

func PublishNew(src, dst string) (map[string]os.FileInfo, error) {
	return nil, RenameNew(src, dst)
}

func PublishChecked(src, dst string, accept func(string, *os.File) bool) (map[string]os.FileInfo, error) {
	return PublishNew(src, dst)
}
