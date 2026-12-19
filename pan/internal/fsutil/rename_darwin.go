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
	err := renameNoReplace(src, dst)
	if errors.Is(err, unix.EINVAL) || errors.Is(err, unix.ENOSYS) || errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EOPNOTSUPP) {
		return copyNew(src, dst)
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

// Keep all sources until every file has been synced and verified. Never
// remove a failed destination by name: it may already contain a user's edit.
func copyNew(src, dst string) (map[string]os.FileInfo, error) {
	type entry struct {
		from, to      string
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
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		if rel == "." {
			rel = ""
		}
		target := filepath.Join(dst, rel)
		var after os.FileInfo
		switch {
		case before.IsDir():
			if err := os.Mkdir(target, before.Mode().Perm()); err != nil {
				return err
			}
			after, err = os.Lstat(target)
		case before.Mode().IsRegular():
			after, err = copyFileNew(path, target, before)
			copied[rel] = after
		default:
			return os.ErrInvalid
		}
		if err != nil {
			return err
		}
		entries = append(entries, entry{path, target, before, after})
		return nil
	})
	if err != nil {
		return nil, err
	}
	for i := len(entries) - 1; i >= 0; i-- {
		e := entries[i]
		if !unchanged(e.from, e.before) || !unchanged(e.to, e.after) {
			return nil, os.ErrInvalid
		}
		if err := os.Remove(e.from); err != nil {
			return nil, err
		}
	}
	return copied, nil
}

var syncCopy = (*os.File).Sync

func copyFileNew(src, dst string, before os.FileInfo) (info os.FileInfo, err error) {
	in, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer in.Close()
	opened, err := in.Stat()
	if err != nil || !os.SameFile(opened, before) {
		return nil, os.ErrInvalid
	}
	out, err := os.OpenFile(dst, os.O_RDWR|os.O_CREATE|os.O_EXCL, before.Mode().Perm())
	if err != nil {
		return nil, err
	}
	defer func() {
		if closeErr := out.Close(); err == nil {
			err = closeErr
		}
	}()
	want, got := sha256.New(), sha256.New()
	if _, err = io.Copy(io.MultiWriter(out, want), in); err != nil {
		return nil, err
	}
	if err = syncCopy(out); err != nil {
		return nil, err
	}
	info, err = out.Stat()
	if err != nil {
		return nil, err
	}
	if _, err = out.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	if _, err = io.Copy(got, out); err != nil {
		return nil, err
	}
	if info.Size() != before.Size() || !bytes.Equal(want.Sum(nil), got.Sum(nil)) {
		return nil, errors.New("下载文件复制校验失败")
	}
	return info, nil
}
