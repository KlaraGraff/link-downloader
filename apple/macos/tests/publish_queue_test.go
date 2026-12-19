package queue

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
	"pandl/internal/fsutil"
	"pandl/internal/share"
)

func TestFinalizeReplacement(t *testing.T) {
	defer fsutil.SetSyncForTest((*os.File).Sync)
	dir := t.TempDir()
	task := &Task{FilePath: filepath.Join(dir, "pack"), Provider: share.Torrent, Tracking: true}
	root := task.workingPath()
	for _, name := range []string{"a", "b"} {
		put(t, filepath.Join(root, name), []byte("data"))
		f, ok := identify(root, name, false)
		if !ok {
			t.Fatal(name)
		}
		task.Outputs = append(task.Outputs, f)
	}
	b := filepath.Join(root, "b")
	fsutil.SetSyncForTest(func(f *os.File) error {
		if filepath.Base(f.Name()) == "a" {
			if err := os.Rename(b, filepath.Join(dir, "saved")); err != nil {
				t.Fatal(err)
			}
			put(t, b, []byte("mine"))
		}
		return f.Sync()
	})
	if err := new(Manager).finalize(task); err == nil {
		t.Fatal("claimed replacement")
	}
	removeOutputs(root, task.Outputs)
	sameFile(t, b, []byte("mine"))
}

func TestFinalizeShortCopy(t *testing.T) {
	defer fsutil.SetSyncForTest((*os.File).Sync)
	final := filepath.Join(t.TempDir(), "film.mkv")
	task := &Task{FilePath: final, Tracking: true}
	put(t, task.workingPath(), []byte("movie"))
	f, ok := identify(task.workingPath(), "", false)
	if !ok {
		t.Fatal("identity")
	}
	task.Outputs = []OutputFile{f}
	m := new(Manager)
	fsutil.SetSyncForTest(func(f *os.File) error {
		if err := f.Truncate(2); err != nil {
			t.Fatal(err)
		}
		return unix.EIO
	})
	for range 2 {
		if err := m.finalize(task); err == nil {
			t.Fatal("accepted interrupted copy")
		}
		gone(t, final)
	}
	fsutil.SetSyncForTest((*os.File).Sync)
	if err := m.finalize(task); err != nil {
		t.Fatal(err)
	}
	sameFile(t, final, []byte("movie"))
	if task.FilePath != final {
		t.Fatal(task.FilePath)
	}
	if err := checkSingle(final, task.Outputs); err != nil {
		t.Fatal(err)
	}
}
