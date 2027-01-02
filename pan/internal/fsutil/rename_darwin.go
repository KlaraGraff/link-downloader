package fsutil

import (
	"bytes"
	"crypto/sha256"
	"errors"
	"io"
	"io/fs"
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
		if moved, done, err := moveNew(src, dst, accept); done || err != nil {
			return moved, err
		}
		return copyNew(src, dst, accept)
	}
	if err != nil {
		return nil, &os.LinkError{Op: "rename", Old: src, New: dst, Err: err}
	}
	return nil, nil
}

// renameOver 会替换目标，只用来换掉自己刚建的空文件或空文件夹。os.Rename 不肯换文件夹。
var renameOver = unix.Rename

var moveNew = moveReserved

// moveReserved 不复制内容：先独占建一个空的占住名字，再把 src 改名过去。已有的文件、文件夹不会被覆盖：
// 占名字时就会报 ErrExist，空文件夹里后来放进了东西时改名也会失败。
// done 为 false 且没有错误时什么都没动，由 copyNew 复制。
func moveReserved(src, dst string, accept func(string, *os.File) bool) (moved map[string]os.FileInfo, done bool, err error) {
	// 系统改名时会带上“._文件名”，那个名字已经有文件的话会被盖掉。
	if _, err := os.Lstat(filepath.Join(filepath.Dir(dst), "._"+filepath.Base(dst))); !os.IsNotExist(err) {
		return nil, false, nil
	}
	files := make(map[string]os.FileInfo)
	err = filepath.WalkDir(src, func(path string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		before, err := d.Info()
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, path)
		if err != nil || !before.Mode().IsRegular() {
			return os.ErrInvalid
		}
		if rel == "." {
			rel = ""
		}
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		defer f.Close()
		if opened, err := f.Stat(); err != nil || !os.SameFile(opened, before) {
			return os.ErrInvalid
		}
		if accept != nil && !accept(rel, f) {
			if _, ok := AppleDouble(path); ok {
				return nil // 随它说明的文件一起移动，不算成品
			}
			return os.ErrInvalid
		}
		files[rel] = before
		return syncCopy(f)
	})
	if err != nil {
		return nil, false, err
	}
	for rel, before := range files {
		if !unchanged(filepath.Join(src, rel), before) {
			return nil, false, os.ErrInvalid
		}
	}
	root, err := os.Open(src)
	if err != nil {
		return nil, false, err
	}
	defer root.Close()
	before, err := root.Stat()
	if err != nil || !unchanged(src, before) {
		return nil, false, os.ErrInvalid
	}
	if single := files[""]; single != nil && !os.SameFile(before, single) {
		return nil, false, os.ErrInvalid
	}
	linked := false
	if before.IsDir() {
		err = replaceReservedDir(src, dst, before.Mode().Perm())
	} else if before.Size() == 0 {
		return nil, false, nil // ExFAT、FAT 的空文件没有固定编号，认不出来
	} else if err = linkNew(src, dst); err == nil {
		linked = true
	} else if noLink(err) {
		err = replaceReserved(src, dst)
	}
	if errors.Is(err, os.ErrExist) {
		return nil, false, err
	}
	if err != nil {
		return nil, false, nil
	}
	// 按打开着的句柄核对：改名后编号即使变了，也认得出是不是同一个。
	now, err := root.Stat()
	if err != nil {
		return nil, false, err
	}
	if placed, err := os.Lstat(dst); err != nil || !os.SameFile(placed, now) {
		return nil, false, os.ErrInvalid
	}
	for rel, before := range files {
		info, err := os.Lstat(filepath.Join(dst, rel))
		if err != nil || !info.Mode().IsRegular() || info.Size() != before.Size() {
			return nil, false, os.ErrInvalid
		}
		files[rel] = info
	}
	if err := syncFolder(filepath.Dir(dst)); err != nil {
		return nil, false, err
	}
	if linked && unchanged(src, before) {
		_ = os.Remove(src)
	}
	return files, true, nil
}

// syncFolder 把改好的名字写到盘上：ExFAT、FAT 没有日志，显示完成后马上拔掉也不能只剩空的占位文件。
// 有的网络盘不支持，那就和以前一样；真的写不进去要报错。
var syncFolder = func(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	err = f.Sync()
	for _, code := range []error{unix.EINVAL, unix.ENOTSUP, unix.EOPNOTSUPP, unix.ENOTTY, unix.ENOSYS, unix.EPERM, unix.EACCES, unix.EBADF} {
		if errors.Is(err, code) {
			return nil
		}
	}
	return err
}

// replaceReserved 独占建一个空文件占住 dst，再用 src 换掉它。没换成就收回空文件。
func replaceReserved(src, dst string) error {
	placeholder, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	reserved, statErr := placeholder.Stat()
	closeErr := placeholder.Close()
	if statErr != nil {
		return statErr
	}
	if closeErr != nil {
		return closeErr
	}
	if !unchanged(dst, reserved) || reserved.Size() != 0 {
		return os.ErrExist
	}
	if err = renameOver(src, dst); err != nil {
		if now, statErr := os.Lstat(dst); statErr == nil && os.SameFile(now, reserved) && now.Size() == 0 {
			_ = os.Remove(dst)
		}
	}
	return err
}

func replaceReservedDir(src, dst string, perm fs.FileMode) error {
	if err := os.Mkdir(dst, perm); err != nil {
		return err
	}
	err := renameOver(src, dst)
	if err == nil {
		return nil
	}
	// 先看是不是空的：macOS 的 rmdir 会把“._”文件一起删掉。
	if left, readErr := os.ReadDir(dst); readErr != nil || len(left) > 0 {
		return os.ErrExist
	}
	_ = os.Remove(dst)
	return err
}

func noLink(err error) bool {
	return errors.Is(err, unix.EXDEV) || errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EOPNOTSUPP) || errors.Is(err, unix.EPERM) || errors.Is(err, unix.ENOSYS)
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
	for _, e := range entries {
		if e.before.IsDir() {
			if err := syncFolder(e.to); err != nil {
				return nil, err
			}
		}
	}
	if err := syncFolder(filepath.Dir(dst)); err != nil {
		return nil, err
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
			if !noLink(err) {
				return nil, err
			}
			if err = replaceReserved(hiddenPath, dst); err != nil {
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
