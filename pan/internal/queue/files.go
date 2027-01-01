package queue

import (
	"errors"
	"os"
	"path/filepath"
	"slices"

	"pandl/internal/engine"
	"pandl/internal/share"
)

// OutputFile 的相对路径为空表示单文件任务。只记录下载器报告的路径，不扫描目录。
type OutputFile struct {
	Relative string `json:"relative"`
	ID       string `json:"id"`
	Size     int64  `json:"size"`
	Modified int64  `json:"modified"`
}

func identify(base, rel string, dir bool) (OutputFile, bool) {
	f, err := inspectOutput(base, rel, dir)
	return f, err == nil
}

var errOutputChanged = errors.New("文件已变动或无法确认归属")

func inspectOutput(base, rel string, dir bool) (OutputFile, error) {
	if rel != "" && !filepath.IsLocal(rel) {
		return OutputFile{}, errOutputChanged
	}
	path := filepath.Join(base, rel)
	for parent := path; parent != filepath.Clean(base); {
		parent = filepath.Dir(parent)
		info, err := os.Lstat(parent)
		if err != nil {
			return OutputFile{}, err
		}
		if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return OutputFile{}, errOutputChanged
		}
	}
	info, err := os.Lstat(path)
	if err != nil {
		return OutputFile{}, err
	}
	if info.IsDir() != dir || (!dir && !info.Mode().IsRegular()) || info.Mode()&os.ModeSymlink != 0 {
		return OutputFile{}, errOutputChanged
	}
	f, err := os.Open(path)
	if err != nil {
		return OutputFile{}, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return OutputFile{}, err
	}
	if !os.SameFile(info, st) {
		return OutputFile{}, errOutputChanged
	}
	id := fileID(f, st)
	if id == "" {
		return OutputFile{}, errOutputChanged
	}
	return OutputFile{Relative: rel, ID: id, Size: st.Size(), Modified: st.ModTime().UnixNano()}, nil
}

// macOS 重启、重新接上移动硬盘后，同一个卷的设备号会变。路径、文件编号、大小和修改时间都没变，
// 才换上现在的设备号。界面可能还拿着旧切片，所以另建一份。
func rebindOutputs(base string, files []OutputFile, dir bool) []OutputFile {
	files = slices.Clone(files)
	for i, f := range files {
		if now, ok := identify(base, f.Relative, dir); ok && renumbered(f.ID, now.ID) &&
			(dir || now.Size == f.Size && now.Modified == f.Modified) {
			files[i].ID = now.ID
		}
	}
	return files
}

// 调用时拿着 filesMu，不拿 mu。
func (m *Manager) rebind(t *Task, path string) {
	if t.FilePath == "" {
		return
	}
	outputs, parents := rebindOutputs(path, t.Outputs, false), t.Parents
	// 目录只登记过编号，两块新格式化的盘会一样。盘上认出了这个任务的文件，才认目录。
	if slices.ContainsFunc(outputs, func(f OutputFile) bool {
		now, ok := identify(path, f.Relative, false)
		return ok && now == f
	}) {
		parents = rebindOutputs(t.Root, t.Parents, true)
	}
	m.mu.Lock()
	t.Outputs, t.Parents = outputs, parents
	m.mu.Unlock()
}

// macOS 上 ExFAT、FAT 的空文件只有临时编号，写进第一批数据后才换成固定的，之后重新接上硬盘也不变。
// h 是核对过归属、一直开着的句柄，它现在的编号就是这个文件的。
func (m *Manager) followFile(t *Task, rel string, h *os.File) {
	st, err := h.Stat()
	if err != nil {
		return
	}
	id := fileID(h, st)
	m.mu.Lock()
	defer m.mu.Unlock()
	i := slices.IndexFunc(t.Outputs, func(f OutputFile) bool { return f.Relative == rel })
	if id == "" || i < 0 || t.Outputs[i].ID == id {
		return
	}
	t.Outputs = slices.Clone(t.Outputs)
	t.Outputs[i].ID = id
	m.saveLocked()
}

// 路径上有文件，但认不出是不是原件，多半是硬盘重新接过。在 rebind 之后调用。
func (t *Task) unclearFiles() bool {
	path := t.workingPath()
	return slices.ContainsFunc(t.Outputs, func(f OutputFile) bool {
		now, ok := identify(path, f.Relative, false)
		if !ok || now == f {
			return false
		}
		// 种子下载中途拔掉硬盘：编号没变，登记的却还是开始时的大小和时间。异常退出另有分块重验。
		if t.Provider == share.Torrent && now.ID == f.ID {
			return t.Crashes == 0 && !t.Recheck
		}
		return remounted(filepath.Join(path, f.Relative), f.ID, now.ID)
	})
}

// 旧文件留在原处不碰，任务换一个新文件从头下载。
func (m *Manager) startOver(t *Task) {
	m.mu.Lock()
	t.FilePath = ""
	t.Parents, t.Outputs = nil, nil
	t.BTPart, t.LegacyBT, t.Recheck = false, false, false
	t.State = engine.State{Size: -1}
	t.Downloaded = 0
	t.Notice = "无法核实原来的下载进度，已保留旧临时文件，改用新文件重新下载。"
	m.mu.Unlock()
}

func (p OutputFile) remove(base string, dir bool) bool {
	return p.removeChecked(base, dir) == nil
}

func (p OutputFile) removeChecked(base string, dir bool) error {
	now, err := inspectOutput(base, p.Relative, dir)
	if err != nil {
		return err
	}
	if now.ID != p.ID || (!dir && now != p) {
		return errOutputChanged
	}
	return os.Remove(filepath.Join(base, p.Relative))
}

func recordOutputs(path string, selected []string, interrupted bool) []OutputFile {
	if len(selected) == 0 {
		selected = []string{""}
	}
	var result []OutputFile
	for _, name := range selected {
		if f, ok := identify(path, name, false); ok {
			result = append(result, f)
		}
		if interrupted && name != "" {
			if f, ok := identify(path, name+".part", false); ok {
				result = append(result, f)
			}
		}
	}
	return result
}

func removeOutputs(path string, files []OutputFile) []RemovalItem {
	items := make([]RemovalItem, len(files))
	for i, f := range files {
		err := f.removeChecked(path, false)
		switch {
		case err == nil:
			items[i].Status = "deleted"
		case errors.Is(err, errOutputChanged):
			items[i].Status, items[i].Reason = "kept", "changed"
		case errors.Is(err, os.ErrNotExist):
			items[i].Status = "missing"
		default:
			items[i].Status = "failed"
		}
		if err != nil || f.Relative == "" {
			continue
		}
		for parent := filepath.Dir(f.Relative); parent != "."; parent = filepath.Dir(parent) {
			if os.Remove(filepath.Join(path, parent)) != nil {
				break
			}
		}
		_ = os.Remove(path) // 只会删掉空目录
	}
	return items
}

// 多个分享任务可能共用几级目录。只登记本次要创建的目录或同批任务已经创建的目录。
func (m *Manager) newParents(t *Task) []string {
	if t.Root == "" {
		return nil
	}
	rel, err := filepath.Rel(t.Root, t.SaveDir)
	if err != nil || !filepath.IsLocal(rel) {
		return nil
	}
	var names []string
	for ; rel != "."; rel = filepath.Dir(rel) {
		dir := filepath.Join(t.Root, rel)
		if _, err := os.Lstat(dir); os.IsNotExist(err) {
			names = append(names, rel)
			continue
		}
		now, ok := identify(t.Root, rel, true)
		if !ok {
			break
		}
		found := false
		m.mu.Lock()
		for _, other := range m.tasks {
			if other.Root == t.Root {
				for _, p := range other.Parents {
					if p.ID == now.ID && p.Relative == rel {
						found = true
						break
					}
				}
			}
			if found {
				break
			}
		}
		m.mu.Unlock()
		if found {
			names = append(names, rel)
		}
	}
	return names
}

func recordParents(root string, names []string) []OutputFile {
	var result []OutputFile
	for _, rel := range names {
		if p, ok := identify(root, rel, true); ok {
			result = append(result, p)
		}
	}
	return result
}
