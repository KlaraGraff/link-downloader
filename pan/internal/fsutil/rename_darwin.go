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
		entries = append(entries, entry{path, filepath.Join(dst, rel), rel, before, nil})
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
			if e.after != nil && unchanged(e.to, e.after) {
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
		if !unchanged(e.from, e.before) || !unchanged(e.to, e.after) {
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
	out, err := os.OpenFile(dst, os.O_RDWR|os.O_CREATE|os.O_EXCL, before.Mode().Perm())
	if err != nil {
		return nil, err
	}
	defer out.Close()
	n, err := io.Copy(out, stage)
	if err == nil {
		err = out.Sync()
	}
	info, statErr := out.Stat()
	if statErr != nil {
		return nil, statErr
	}
	if err != nil || !matches(out, before.Size(), want.Sum(nil)) {
		prefix := sha256.New()
		_, readErr := io.CopyN(prefix, io.NewSectionReader(stage, 0, n), n)
		if readErr == nil && info.Size() == n && matches(out, n, prefix.Sum(nil)) && unchanged(dst, info) {
			_ = os.Remove(dst)
		}
		if err == nil {
			err = os.ErrInvalid
		}
		return nil, err
	}
	if err = out.Close(); err != nil {
		return info, err
	}
	return info, nil
}

func matches(file *os.File, size int64, digest []byte) bool {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return false
	}
	got := sha256.New()
	n, err := io.Copy(got, file)
	return err == nil && n == size && bytes.Equal(digest, got.Sum(nil))
}
