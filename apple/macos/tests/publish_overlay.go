// Compiled only through the Darwin queue test overlay.
package fsutil

import (
	"golang.org/x/sys/unix"
	"os"
)

func init() {
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
}

func SetSyncForTest(fn func(*os.File) error) {
	syncCopy = fn
}

// CopyOnlyForTest skips the move and tests the copy.
func CopyOnlyForTest() (restore func()) {
	old := moveNew
	moveNew = func(_, _ string, _ func(string, *os.File) bool) (map[string]os.FileInfo, bool, error) {
		return nil, false, nil
	}
	return func() { moveNew = old }
}
