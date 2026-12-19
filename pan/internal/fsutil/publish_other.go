//go:build !darwin

package fsutil

import "os"

func PublishNew(src, dst string) (map[string]os.FileInfo, error) {
	return nil, RenameNew(src, dst)
}
