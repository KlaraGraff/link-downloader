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
