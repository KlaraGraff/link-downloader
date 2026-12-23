package fsutil

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"io"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

var renameNoReplace = func(src, dst string) error {
	return unix.RenamexNp(src, dst, unix.RENAME_EXCL)
}

func RenameNew(src, dst string) error {
	_, err := PublishNew(src, dst)
	return err
}

// PublishNew returns the new identities only when a volume requires copying.
// Never use a replacing rename after a separate existence check.
func PublishNew(src, dst string) (map[string]os.FileInfo, error) {
	return PublishChecked(src, dst, nil)
}

func PublishChecked(src, dst string, accept func(string, *os.File) bool) (map[string]os.FileInfo, error) {
	err := renameNoReplace(src, dst)
	if errors.Is(err, unix.EINVAL) || errors.Is(err, unix.ENOSYS) || errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EOPNOTSUPP) {
		return copyNew(src, dst, accept)
	}
	if err != nil {
		return nil, &os.LinkError{Op: "rename", Old: src, New: dst, Err: err}
	}
	return nil, nil
}

func unchanged(path string, original os.FileInfo) bool {
	now, err := os.Lstat(path)
	return err == nil && os.SameFile(now, original) &&
		(now.IsDir() || now.Size() == original.Size() && now.ModTime().Equal(original.ModTime()))
}

// Snapshot the entire tree before copying. A late directory entry must not
// become an owned output merely because it has the expected name and size.
func copyNew(src, dst string, accept func(string, *os.File) bool) (map[string]os.FileInfo, error) {
	type entry struct {
		from, to, rel string
		before, after os.FileInfo
		digest        []byte
	}
	var entries []entry
	copied := make(map[string]os.FileInfo)
	err := filepath.WalkDir(src, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		before, err := d.Info()
		if err != nil {
			return err
		}
		if !before.IsDir() && !before.Mode().IsRegular() {
			return os.ErrInvalid
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		if rel == "." {
			rel = ""
		}
		if _, ok := AppleDouble(path); ok && accept != nil && !accepted(path, rel, accept) {
			return nil // 随它说明的文件一起被系统删掉
		}
		var digest []byte
		if !before.IsDir() {
			digest, err = digestFile(path)
			if err != nil {
				return err
			}
		}
		entries = append(entries, entry{from: path, to: filepath.Join(dst, rel), rel: rel, before: before, digest: digest})
		return nil
	})
	if err != nil {
		return nil, err
	}
	committed := false
	defer func() {
		if committed {
			return
		}
		for i := len(entries) - 1; i >= 0; i-- {
			e := entries[i]
			if e.after != nil && unchanged(e.to, e.after) && sameDigest(e.to, e.digest) {
				_ = os.Remove(e.to)
			}
		}
	}()
	for i := range entries {
		e := &entries[i]
		if !unchanged(e.from, e.before) {
			return nil, os.ErrInvalid
		}
		if e.before.IsDir() {
			if err := os.Mkdir(e.to, e.before.Mode().Perm()); err != nil {
				return nil, err
			}
			e.after, err = os.Lstat(e.to)
		} else {
			e.after, err = copyFileNew(e.from, e.to, e.rel, e.before, accept)
			copied[e.rel] = e.after
		}
		if err != nil {
			return nil, err
		}
	}
	for _, e := range entries {
		if !unchanged(e.from, e.before) || !sameDigest(e.from, e.digest) || !unchanged(e.to, e.after) || !sameDigest(e.to, e.digest) {
			return nil, os.ErrInvalid
		}
	}
	// From here the verified destination is authoritative. An interrupted
	// cleanup may leave staging files, but must never restart publication.
	committed = true
	for i := len(entries) - 1; i >= 0; i-- {
		e := entries[i]
		if unchanged(e.from, e.before) && unchanged(e.to, e.after) {
			_ = os.Remove(e.from)
		}
	}
	return copied, nil
}

func accepted(path, rel string, accept func(string, *os.File) bool) bool {
	f, err := os.Open(path)
	if err != nil {
		return true
	}
	defer f.Close()
	return accept(rel, f)
}

func digestFile(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	h := sha256.New()
	_, err = io.Copy(h, f)
	return h.Sum(nil), err
}
func sameDigest(path string, want []byte) bool {
	if want == nil {
		return true
	}
	got, err := digestFile(path)
	return err == nil && bytes.Equal(got, want)
}

var linkNew = os.Link
var syncCopy = (*os.File).Sync

func copyFileNew(src, dst, rel string, before os.FileInfo, accept func(string, *os.File) bool) (os.FileInfo, error) {
	in, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer in.Close()
	opened, err := in.Stat()
	if err != nil || !os.SameFile(opened, before) || !unchanged(src, before) || (accept != nil && !accept(rel, in)) {
		return nil, os.ErrInvalid
	}
	dir, err := os.MkdirTemp(filepath.Dir(dst), ".publish-")
	if err != nil {
		return nil, err
	}
	folder, err := os.Lstat(dir)
	if err != nil {
		return nil, err
	}
	defer func() {
		if unchanged(dir, folder) {
			_ = os.Remove(dir)
		}
	}()
	tmp := filepath.Join(dir, filepath.Base(dst))
	stage, err := os.OpenFile(tmp, os.O_RDWR|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return nil, err
	}
	defer stage.Close()
	created, err := stage.Stat()
	if err != nil || !unchanged(tmp, created) {
		return nil, os.ErrInvalid
	}
	if err = os.Remove(tmp); err != nil {
		return nil, err
	}
	want := sha256.New()
	if _, err = io.Copy(io.MultiWriter(stage, want), in); err != nil {
		return nil, err
	}
	if err = syncCopy(stage); err != nil {
		return nil, err
	}
	if !matches(stage, before.Size(), want.Sum(nil)) || !unchanged(src, before) {
		return nil, os.ErrInvalid
	}
	if _, err = stage.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	hidden, err := os.CreateTemp(filepath.Dir(dst), ".publish-*")
	if err != nil {
		return nil, err
	}
	hiddenPath := hidden.Name()
	created, err = hidden.Stat()
	if err != nil {
		_ = hidden.Close()
		return nil, err
	}
	defer func() {
		_ = hidden.Close()
		if now, err := os.Lstat(hiddenPath); err == nil && os.SameFile(now, created) {
			_ = os.Remove(hiddenPath)
		}
	}()
	_, err = io.Copy(hidden, stage)
	// ExFAT、FAT 的空文件写进数据后会换编号，照开着的句柄更新，失败时才认得出该删的是它。
	if now, statErr := hidden.Stat(); statErr == nil {
		created = now
	}
	if err != nil {
		return nil, err
	}
	if err = hidden.Sync(); err != nil {
		return nil, err
	}
	info, err := hidden.Stat()
	if err != nil {
		return nil, err
	}
	if !matches(hidden, before.Size(), want.Sum(nil)) || !unchanged(hiddenPath, info) {
		return nil, os.ErrInvalid
	}
	if err = hidden.Close(); err != nil {
		return nil, err
	}
	if err = renameNoReplace(hiddenPath, dst); err != nil {
		if !errors.Is(err, unix.EINVAL) && !errors.Is(err, unix.ENOTSUP) && !errors.Is(err, unix.EOPNOTSUPP) && !errors.Is(err, unix.ENOSYS) {
			return nil, err
		}
		if err = linkNew(hiddenPath, dst); err != nil {
			if !errors.Is(err, unix.EXDEV) && !errors.Is(err, unix.ENOTSUP) && !errors.Is(err, unix.EOPNOTSUPP) && !errors.Is(err, unix.EPERM) && !errors.Is(err, unix.ENOSYS) {
				return nil, err
			}
			placeholder, openErr := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
			if openErr != nil {
				return nil, openErr
			}
			reserved, statErr := placeholder.Stat()
			closeErr := placeholder.Close()
			if statErr != nil {
				return nil, statErr
			}
			if closeErr != nil {
				return nil, closeErr
			}
			if !unchanged(dst, reserved) || reserved.Size() != 0 {
				return nil, os.ErrExist
			}
			if err = os.Rename(hiddenPath, dst); err != nil {
				if now, statErr := os.Lstat(dst); statErr == nil && os.SameFile(now, reserved) && now.Size() == 0 {
					_ = os.Remove(dst)
				}
				return nil, err
			}
			info, err = os.Lstat(dst)
			if err != nil {
				return nil, err
			}
		}
	}
	if !unchanged(dst, info) || !sameDigest(dst, want.Sum(nil)) {
		return nil, os.ErrInvalid
	}
	return info, nil
}

func copyExclusive(src, dst string) (os.FileInfo, error) {
	in, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return nil, err
	}
	_, err = io.Copy(out, in)
	if err == nil {
		err = out.Sync()
	}
	info, statErr := out.Stat()
	closeErr := out.Close()
	if err != nil {
		return nil, err
	}
	if statErr != nil {
		return nil, statErr
	}
	return info, closeErr
}

func matches(file *os.File, size int64, digest []byte) bool {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return false
	}
	got := sha256.New()
	n, err := io.Copy(got, file)
	return err == nil && n == size && bytes.Equal(digest, got.Sum(nil))
}
