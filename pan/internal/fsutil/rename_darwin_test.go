package fsutil

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

// exFAT、FAT 等文件系统不认 RENAME_EXCL。收尾改名要退回独占复制，已有文件仍不能被覆盖。
func TestRenameNewWithoutNoReplaceSupport(t *testing.T) {
	t.Run("move", func(t *testing.T) { renameWithoutNoReplace(t, 3) })
	t.Run("copy", func(t *testing.T) { copyOnly(t); renameWithoutNoReplace(t, 5) })
}

// copyOnly 让改名走不通，只测复制。
func copyOnly(t *testing.T) {
	old := moveNew
	moveNew = func(_, _ string, _ func(string, *os.File) bool) (map[string]os.FileInfo, bool, error) {
		return nil, false, nil
	}
	t.Cleanup(func() { moveNew = old })
}

func renameWithoutNoReplace(t *testing.T, want int) {
	for _, code := range []error{unix.EINVAL, unix.ENOSYS, unix.ENOTSUP} {
		calls := 0
		old := renameNoReplace
		renameNoReplace = func(src, dst string) error { calls++; return code }
		dir := t.TempDir()
		a, b := filepath.Join(dir, "tmp"), filepath.Join(dir, "final")
		for _, name := range []string{a, b} {
			if err := os.WriteFile(name, []byte(name), 0600); err != nil {
				t.Fatal(err)
			}
		}
		err := RenameNew(a, b)
		if !errors.Is(err, os.ErrExist) {
			t.Fatalf("%v 目标已存在时应拒绝，得到 %v", code, err)
		}
		for _, name := range []string{a, b} {
			if got, err := os.ReadFile(name); err != nil || string(got) != name {
				t.Fatalf("%v 源文件或目标文件被修改", code)
			}
		}
		if err := RenameNew(a, b+"2"); err != nil {
			t.Fatalf("%v 目标不存在时应改名成功，得到 %v", code, err)
		}
		if got, err := os.ReadFile(b + "2"); err != nil || string(got) != a {
			t.Fatalf("%v 改名后的内容不对", code)
		}
		if _, err := os.Lstat(a); !os.IsNotExist(err) {
			t.Fatalf("%v 原文件还在", code)
		}
		// 文件夹（多文件种子的临时目录）同样要能改名。
		if err := os.Mkdir(filepath.Join(dir, "d.pandl"), 0700); err != nil {
			t.Fatal(err)
		}
		if err := RenameNew(filepath.Join(dir, "d.pandl"), filepath.Join(dir, "d")); err != nil {
			t.Fatalf("%v 文件夹改名失败 %v", code, err)
		}
		renameNoReplace = old
		if calls != want {
			t.Fatalf("%v 应先试原子改名，实际调用 %d 次", code, calls)
		}
	}
	// 其他错误不退回复制。
	old := renameNoReplace
	defer func() { renameNoReplace = old }()
	renameNoReplace = func(src, dst string) error { return unix.EACCES }
	dir := t.TempDir()
	a := filepath.Join(dir, "tmp")
	if err := os.WriteFile(a, []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := RenameNew(a, filepath.Join(dir, "final")); !errors.Is(err, unix.EACCES) {
		t.Fatalf("权限错误应原样返回，得到 %v", err)
	}
	if _, err := os.Lstat(a); err != nil {
		t.Fatal("权限错误后原文件应保留")
	}
}

func TestRenameNewFallbackDoesNotMoveSymlink(t *testing.T) {
	t.Run("move", doesNotMoveSymlink)
	t.Run("copy", func(t *testing.T) { copyOnly(t); doesNotMoveSymlink(t) })
}

func doesNotMoveSymlink(t *testing.T) {
	old := renameNoReplace
	defer func() { renameNoReplace = old }()
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	dir := t.TempDir()
	src, dst := filepath.Join(dir, "partial"), filepath.Join(dir, "final")
	if err := os.Symlink("foreign", src); err != nil {
		t.Fatal(err)
	}
	if err := RenameNew(src, dst); err == nil {
		t.Fatal("unexpected symlink publication")
	}
	if _, err := os.Lstat(src); err != nil {
		t.Fatal(err)
	}
}

func TestRenameNewFallbackRaceAndInterruptedCopy(t *testing.T) {
	copyOnly(t)
	old, sync := renameNoReplace, syncCopy
	defer func() { renameNoReplace, syncCopy = old, sync }()
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	dir := t.TempDir()
	src, dst := filepath.Join(dir, "partial"), filepath.Join(dir, "final")
	if err := os.Mkdir(src, 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"a", "b"} {
		if err := os.WriteFile(filepath.Join(src, name), []byte(name), 0600); err != nil {
			t.Fatal(err)
		}
	}
	syncCopy = func(f *os.File) error {
		if err := os.WriteFile(filepath.Join(dst, "b"), []byte("personal"), 0600); err != nil {
			t.Fatal(err)
		}
		return sync(f)
	}
	if err := RenameNew(src, dst); !errors.Is(err, os.ErrExist) {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(filepath.Join(dst, "b")); err != nil || string(got) != "personal" {
		t.Fatal("overwrote competitor")
	}
	syncCopy = func(*os.File) error { return unix.EIO }
	if err := RenameNew(src, dst+"2"); !errors.Is(err, unix.EIO) {
		t.Fatal(err)
	}
	for _, name := range []string{"a", "b"} {
		if got, err := os.ReadFile(filepath.Join(src, name)); err != nil || string(got) != name {
			t.Fatal("lost source")
		}
	}
	syncCopy = sync
	copied, err := PublishNew(src, dst+"3")
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"a", "b"} {
		st, err := os.Stat(filepath.Join(dst+"3", name))
		if err != nil || !os.SameFile(st, copied[name]) {
			t.Fatal("wrong output identity")
		}
	}
}

func TestCopyTreePreservesSourcesOnChange(t *testing.T) {
	copyOnly(t)
	for _, replacement := range []bool{true, false} {
		dir := t.TempDir()
		src, dst := filepath.Join(dir, "pack.pandl"), filepath.Join(dir, "pack")
		if err := os.Mkdir(src, 0700); err != nil {
			t.Fatal(err)
		}
		a, b := filepath.Join(src, "a"), filepath.Join(src, "b")
		for _, p := range []string{a, b} {
			if err := os.WriteFile(p, []byte("data"), 0600); err != nil {
				t.Fatal(err)
			}
		}
		old, sync := renameNoReplace, syncCopy
		renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
		syncCopy = func(f *os.File) error {
			if replacement && filepath.Base(f.Name()) == "a" {
				if err := os.Rename(b, filepath.Join(dir, "saved")); err != nil {
					t.Fatal(err)
				}
				return os.WriteFile(b, []byte("mine"), 0600)
			}
			if !replacement && filepath.Base(f.Name()) == "b" {
				return os.WriteFile(filepath.Join(dst, "a"), []byte("user edit"), 0600)
			}
			return sync(f)
		}
		_, err := PublishNew(src, dst)
		renameNoReplace, syncCopy = old, sync
		if err == nil {
			t.Error("published changed tree")
		}
		want := "data"
		if replacement {
			want = "mine"
		}
		if got, err := os.ReadFile(b); err != nil || string(got) != want {
			t.Errorf("lost %s: %v", want, err)
		}
		if _, err := os.Stat(a); err != nil {
			t.Error(err)
		}
	}
}

func TestCopyRetryUsesOriginalName(t *testing.T) {
	copyOnly(t)
	old, sync := renameNoReplace, syncCopy
	defer func() { renameNoReplace, syncCopy = old, sync }()
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	dir := t.TempDir()
	src, dst := filepath.Join(dir, "film.pandl"), filepath.Join(dir, "film")
	if err := os.WriteFile(src, []byte("movie"), 0600); err != nil {
		t.Fatal(err)
	}
	syncCopy = func(f *os.File) error {
		if err := f.Truncate(2); err != nil {
			t.Fatal(err)
		}
		return unix.EIO
	}
	for range 2 {
		if err := RenameNew(src, dst); !errors.Is(err, unix.EIO) {
			t.Fatal(err)
		}
		if _, err := os.Lstat(dst); !os.IsNotExist(err) {
			t.Fatal("partial final")
		}
	}
	syncCopy = sync
	if err := RenameNew(src, dst); err != nil {
		t.Fatal(err)
	}
	if got, err := os.ReadFile(dst); err != nil || string(got) != "movie" {
		t.Fatal(err)
	}
}

func TestKilledWriterLeavesNoFinalBytes(t *testing.T) {
	copyOnly(t)
	old, syncFn := renameNoReplace, syncCopy
	defer func() { renameNoReplace, syncCopy = old, syncFn }()
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	dir := t.TempDir()
	src, dst := filepath.Join(dir, "stage"), filepath.Join(dir, "final")
	if err := os.WriteFile(src, []byte("complete"), 0600); err != nil {
		t.Fatal(err)
	}
	syncCopy = func(f *os.File) error { return unix.EIO }
	if err := RenameNew(src, dst); !errors.Is(err, unix.EIO) {
		t.Fatal(err)
	}
	if _, err := os.Lstat(dst); !os.IsNotExist(err) {
		t.Fatal("partial final bytes visible")
	}
	if got, err := os.ReadFile(src); err != nil || string(got) != "complete" {
		t.Fatal("source lost")
	}
}

func TestLateDestinationWinsWithoutExclusiveRename(t *testing.T) {
	t.Run("move", lateDestinationWins)
	t.Run("copy", func(t *testing.T) { copyOnly(t); lateDestinationWins(t) })
}

func lateDestinationWins(t *testing.T) {
	oldRename, oldLink := renameNoReplace, linkNew
	defer func() { renameNoReplace, linkNew = oldRename, oldLink }()
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	for _, code := range []error{nil, unix.EXDEV, unix.ENOTSUP, unix.EPERM} {
		dir := t.TempDir()
		src, dst := filepath.Join(dir, "stage"), filepath.Join(dir, "film")
		if err := os.WriteFile(src, []byte("owned"), 0600); err != nil {
			t.Fatal(err)
		}
		linkNew = func(from, to string) error {
			if to == dst {
				if err := os.WriteFile(to, []byte("personal"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if code != nil {
				return code
			}
			return os.Link(from, to)
		}
		if err := RenameNew(src, dst); !errors.Is(err, os.ErrExist) {
			t.Fatalf("%v: %v", code, err)
		}
		if got, err := os.ReadFile(dst); err != nil || string(got) != "personal" {
			t.Fatal("lost competitor")
		}
		if err := RenameNew(src, dst+"2"); err != nil {
			t.Fatal(err)
		}
		if got, err := os.ReadFile(dst + "2"); err != nil || string(got) != "owned" {
			t.Fatal("lost source")
		}
		if files, err := os.ReadDir(dir); err != nil || len(files) != 2 {
			t.Fatal("left staging files")
		}
	}
}

// ExFAT 的 “._文件名” 不是成品，也不能让整个文件夹交付不了。登记过的同名成品照常复制。
func TestCopyTreeSkipsAppleDouble(t *testing.T) {
	copyOnly(t)
	old := renameNoReplace
	defer func() { renameNoReplace = old }()
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	dir := t.TempDir()
	src, dst := filepath.Join(dir, "src"), filepath.Join(dir, "dst")
	if err := os.Mkdir(src, 0700); err != nil {
		t.Fatal(err)
	}
	double := "\x00\x05\x16\x07rest"
	for name, body := range map[string]string{"a": "data", "._a": double, "._own": double} {
		if err := os.WriteFile(filepath.Join(src, name), []byte(body), 0600); err != nil {
			t.Fatal(err)
		}
	}
	accept := func(rel string, _ *os.File) bool { return rel == "a" || rel == "._own" }
	copied, err := PublishChecked(src, dst, accept)
	if err != nil || len(copied) != 2 || copied["a"] == nil || copied["._own"] == nil {
		t.Fatalf("%v %v", copied, err)
	}
	if _, err := os.Lstat(filepath.Join(dst, "._a")); !os.IsNotExist(err) {
		t.Fatal("系统配的文件不该当成品复制")
	}
}

// 像 ExFAT、FAT32 那样既没有独占改名，也没有硬链接。返回 src（文件或有两个文件的文件夹）和 dst。
func plainDisk(t *testing.T, folder bool) (src, dst string) {
	oldRename, oldLink, oldOver := renameNoReplace, linkNew, renameOver
	t.Cleanup(func() { renameNoReplace, linkNew, renameOver = oldRename, oldLink, oldOver })
	renameNoReplace = func(_, _ string) error { return unix.ENOTSUP }
	linkNew = func(_, _ string) error { return unix.ENOTSUP }
	dir := t.TempDir()
	src, dst = filepath.Join(dir, "film.pandl"), filepath.Join(dir, "film")
	if !folder {
		write(t, src, "owned")
		return
	}
	write(t, filepath.Join(src, "a"), "owned")
	write(t, filepath.Join(src, "sub", "b"), "owned")
	write(t, filepath.Join(src, "sub", "empty"), "")
	return
}

func write(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
}

func holds(t *testing.T, path, body string) {
	t.Helper()
	if got, err := os.ReadFile(path); err != nil || string(got) != body {
		t.Fatalf("%s: %q %v", filepath.Base(path), got, err)
	}
}

// 不再读写整个文件：放好以后还是原来那个文件。
func TestMoveWithoutCopy(t *testing.T) {
	for _, folder := range []bool{false, true} {
		src, dst := plainDisk(t, folder)
		names := []string{""}
		if folder {
			names = []string{"a", filepath.Join("sub", "b"), filepath.Join("sub", "empty")}
		}
		before := map[string]os.FileInfo{}
		for _, name := range names {
			before[name], _ = os.Lstat(filepath.Join(src, name))
		}
		moved, err := PublishNew(src, dst)
		if err != nil || len(moved) != len(names) {
			t.Fatal(moved, err)
		}
		for _, name := range names {
			now, err := os.Lstat(filepath.Join(dst, name))
			if err != nil || !os.SameFile(now, before[name]) || !os.SameFile(now, moved[name]) {
				t.Fatalf("%q was copied: %v", name, err)
			}
		}
		if left, err := os.ReadDir(filepath.Dir(dst)); err != nil || len(left) != 1 {
			t.Fatal(left, err)
		}
	}
}

func TestMoveNeverReplacesLateFiles(t *testing.T) {
	for _, folder := range []bool{false, true} {
		src, dst := plainDisk(t, folder)
		personal, own := dst, src
		if folder {
			personal, own = filepath.Join(dst, "mine"), filepath.Join(src, "a")
		}
		put := func() { write(t, personal, "personal") }
		if folder { // 占好名字以后、改名以前放进去
			real := renameOver
			renameOver = func(a, b string) error { put(); return real(a, b) }
		} else {
			linkNew = func(_, _ string) error { put(); return unix.ENOTSUP }
		}
		if _, err := PublishNew(src, dst); !errors.Is(err, os.ErrExist) {
			t.Fatal(err)
		}
		holds(t, personal, "personal")
		holds(t, own, "owned")
	}
}

// 改名会带上“._文件名”。那个名字有别人的文件时改为复制，不盖掉它。
func TestMoveKeepsForeignAppleDouble(t *testing.T) {
	src, dst := plainDisk(t, false)
	other := filepath.Join(filepath.Dir(dst), "._film")
	write(t, other, "personal")
	before, _ := os.Lstat(src)
	moved, err := PublishNew(src, dst)
	if err != nil || os.SameFile(before, moved[""]) {
		t.Fatal("should have been copied", err)
	}
	holds(t, other, "personal")
	holds(t, dst, "owned")
}

func TestMoveFallsBackToCopy(t *testing.T) {
	for _, folder := range []bool{false, true} {
		src, dst := plainDisk(t, folder)
		real, first := renameOver, true
		renameOver = func(a, b string) error {
			if first {
				first = false
				return unix.EINVAL
			}
			return real(a, b)
		}
		if _, err := PublishNew(src, dst); err != nil || first {
			t.Fatal(err)
		}
		if folder {
			dst = filepath.Join(dst, "a")
		}
		holds(t, dst, "owned")
		if _, err := os.Lstat(src); !os.IsNotExist(err) {
			t.Fatal("source left")
		}
	}
}

func TestMoveRefusesChangedSource(t *testing.T) {
	for _, folder := range []bool{false, true} {
		src, dst := plainDisk(t, folder)
		own := src
		if folder {
			own = filepath.Join(src, "sub", "b")
		}
		if _, err := PublishChecked(src, dst, func(rel string, _ *os.File) bool { return rel == "a" }); err == nil {
			t.Fatal("moved a file that is not ours")
		}
		old := syncCopy
		syncCopy = func(*os.File) error { write(t, own, "someone else"); return nil }
		_, err := PublishNew(src, dst)
		syncCopy = old
		if err == nil {
			t.Fatal("moved a changed file")
		}
		holds(t, own, "someone else")
		if _, err := os.Lstat(dst); !os.IsNotExist(err) {
			t.Fatal("published")
		}
	}
}

// 名字也写到盘上才算完成；写不进去时，内容不能丢。
func TestFinishedNameIsFlushed(t *testing.T) {
	old := syncFolder
	defer func() { syncFolder = old }()
	check := func(t *testing.T) {
		for _, folder := range []bool{false, true} {
			for _, fail := range []error{nil, unix.EIO} {
				src, dst := plainDisk(t, folder)
				flushed := false
				syncFolder = func(path string) error {
					if path == filepath.Dir(dst) {
						_, err := os.Lstat(dst)
						flushed = err == nil
						return fail
					}
					return nil
				}
				_, err := PublishNew(src, dst)
				if !flushed || !errors.Is(err, fail) {
					t.Fatal(flushed, err)
				}
				name := dst
				if _, err := os.Lstat(dst); err != nil {
					name = src
				}
				if folder {
					name = filepath.Join(name, "a")
				}
				holds(t, name, "owned")
			}
		}
	}
	t.Run("move", check)
	t.Run("copy", func(t *testing.T) { copyOnly(t); check(t) })
}
