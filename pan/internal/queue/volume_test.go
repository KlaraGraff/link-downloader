//go:build !windows

package queue

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"pandl/internal/config"
	"pandl/internal/engine"
	"pandl/internal/share"
)

// 同一个卷换了设备号，等于登记里的设备号和现在的不同。
func otherDevice(files []OutputFile) {
	for i, f := range files {
		_, ino, _ := strings.Cut(f.ID, ":")
		files[i].ID = "dead:" + ino
	}
}

// 改写存盘的任务，模拟重启或重新接上移动硬盘。
func editSaved(t *testing.T, dataDir string, edit func(*Task)) {
	t.Helper()
	path := filepath.Join(dataDir, "tasks.json")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var obj map[string]json.RawMessage
	var tasks []*Task
	if err := json.Unmarshal(raw, &obj); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(obj["tasks"], &tasks); err != nil || len(tasks) != 1 || len(tasks[0].Outputs) != 1 {
		t.Fatalf("存盘内容不对：%v %s", err, raw)
	}
	edit(tasks[0])
	obj["tasks"], _ = json.Marshal(tasks)
	if raw, err = json.Marshal(obj); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0600); err != nil {
		t.Fatal(err)
	}
}

// 下到一半时关掉软件，改写存盘内容后再打开。
func reopenHalfway(t *testing.T, edit func(*Task)) (*Manager, string, string, []byte) {
	t.Helper()
	tail := make(chan struct{})
	fs := &fileServer{data: randBytes(4 << 20), tail: tail}
	srv := httptest.NewServer(fs)
	t.Cleanup(srv.Close)
	dataDir := t.TempDir()
	m := newManager(t, dataDir, t.TempDir(), nil, nil)
	defer m.Close()
	id := addURL(t, m, srv.URL+"/a.bin").ID
	waitFor(t, "开始有进度", func() bool { g, _ := m.Get(id); return g.Downloaded > 256<<10 })
	g, _ := m.Get(id)
	m.Close()
	close(tail)
	editSaved(t, dataDir, func(task *Task) {
		otherDevice(task.Outputs)
		edit(task)
	})
	m = newManager(t, dataDir, t.TempDir(), nil, func(s *config.Settings) { s.MaxAutoRetries = 0 })
	t.Cleanup(m.Close)
	return m, id, g.FilePath, fs.data
}

func TestResumeOnRenumberedVolume(t *testing.T) {
	m, id, path, data := reopenHalfway(t, func(*Task) {})
	got := singleResult(t, m, id)
	if got.Status != StatusCompleted || got.FilePath != path || got.Notice != "" {
		t.Fatalf("应接着原文件下完：%s %s %s %s", got.Status, got.Error, got.FilePath, got.Notice)
	}
	sameFile(t, path, data)
}

// 设备号变了，文件也对不上：旧文件不碰，另起新文件，不能一直失败。
func TestRenumberedVolumeKeepsUnclearFiles(t *testing.T) {
	for name, edit := range map[string]func(*Task){
		"编号不同":   func(v *Task) { v.Outputs[0].ID += "0" },
		"大小不同":   func(v *Task) { v.Outputs[0].Size-- },
		"修改时间不同": func(v *Task) { v.Outputs[0].Modified-- },
	} {
		t.Run(name, func(t *testing.T) {
			m, id, path, data := reopenHalfway(t, edit)
			before, err := os.ReadFile(path + partialExt)
			if err != nil {
				t.Fatal(err)
			}
			got := singleResult(t, m, id)
			if got.Status != StatusCompleted || got.FilePath == path || got.Notice == "" {
				t.Fatalf("应另起新文件下完：%s %s %s", got.Status, got.Error, got.FilePath)
			}
			sameFile(t, got.FilePath, data)
			if err := m.Remove(id, true); err != nil {
				t.Fatal(err)
			}
			sameFile(t, path+partialExt, before)
		})
	}
}

func TestCrashOnRenumberedVolumeStartsNewFile(t *testing.T) {
	m, id, path, data := reopenHalfway(t, func(v *Task) {
		v.Status = StatusRunning
		v.Outputs[0].Modified--
	})
	before, err := os.ReadFile(path + partialExt)
	if err != nil {
		t.Fatal(err)
	}
	got := singleResult(t, m, id)
	if got.Status != StatusCompleted || got.FilePath == path || got.Notice == "" {
		t.Fatalf("应另起新文件下完：%s %s %s", got.Status, got.Error, got.FilePath)
	}
	sameFile(t, got.FilePath, data)
	sameFile(t, path+partialExt, before)
}

func TestRemoveOnRenumberedVolume(t *testing.T) {
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	root := t.TempDir()
	dir := filepath.Join(root, "share")
	if err := os.Mkdir(dir, 0755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "a.bin")
	if err := os.WriteFile(path+partialExt, []byte("part"), 0600); err != nil {
		t.Fatal(err)
	}
	v := &Task{ID: "x", FilePath: path, SaveDir: dir, Root: root, Tracking: true,
		Outputs: recordOutputs(path+partialExt, nil, false), Parents: recordParents(root, []string{"share"})}
	otherDevice(v.Outputs)
	otherDevice(v.Parents)
	if items := m.removeLocal(v, false, true); len(items) != 1 || items[0].Status != "deleted" {
		t.Fatalf("自己的临时文件应删掉：%+v", items)
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatalf("自己建的空目录应收回：%v", err)
	}
}

// 两块新格式化的盘，先后建的目录编号一样。只有空目录、没有这个任务的文件时，不是我们的盘。
func TestRemoveKeepsFoldersOfAnotherDisk(t *testing.T) {
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	root := t.TempDir()
	dir := filepath.Join(root, "share")
	if err := os.Mkdir(dir, 0755); err != nil {
		t.Fatal(err)
	}
	v := &Task{ID: "x", FilePath: filepath.Join(dir, "a.bin"), SaveDir: dir, Root: root, Tracking: true,
		Outputs: []OutputFile{{ID: "dead:1", Size: 4}}, Parents: recordParents(root, []string{"share"})}
	otherDevice(v.Parents)
	m.removeLocal(v, false, true)
	if _, err := os.Lstat(dir); err != nil {
		t.Fatalf("别的盘上的空目录不能删：%v", err)
	}
}

// 下载中途拔掉硬盘：进度已清零，盘上的文件比登记的新。
func TestPulledOutDuringDownloadStartsOver(t *testing.T) {
	for name, edit := range map[string]func(*Task){
		"设备号没变": func(v *Task) { v.Outputs[0].Modified-- },
		"设备号变了": func(v *Task) { v.Outputs[0].Modified--; otherDevice(v.Outputs) },
	} {
		t.Run(name, func(t *testing.T) {
			m, id, path, data := reopenHalfway(t, func(v *Task) {
				_, ino, _ := strings.Cut(v.Outputs[0].ID, ":")
				now, _ := identify(v.FilePath+partialExt, "", false)
				if !strings.HasSuffix(now.ID, ":"+ino) {
					t.Fatalf("不是同一个文件：%s %s", now.ID, ino)
				}
				v.Outputs[0].ID = now.ID
				edit(v)
				v.State, v.Downloaded = engine.State{Size: v.Size}, 0
			})
			before, err := os.ReadFile(path + partialExt)
			if err != nil {
				t.Fatal(err)
			}
			got := singleResult(t, m, id)
			if got.Status != StatusCompleted || got.FilePath == path || got.Notice == "" {
				t.Fatalf("应另起新文件下完：%s %s %s", got.Status, got.Error, got.FilePath)
			}
			sameFile(t, got.FilePath, data)
			sameFile(t, path+partialExt, before)
		})
	}
}

// 有整文件校验值时，异常退出后同一个文件可以接着用；设备号也变了就分不清，不能接。
func TestCrashWithChecksumNeedsTheSameNumber(t *testing.T) {
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	path := filepath.Join(t.TempDir(), "a.bin")
	if err := os.WriteFile(path+partialExt, []byte("part"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, moved := range []bool{false, true} {
		v := &Task{ID: "x", FilePath: path, Tracking: true, Recheck: true, Downloaded: 2,
			State: engine.State{Size: 9, Started: true}, Outputs: recordOutputs(path+partialExt, nil, false)}
		v.Outputs[0].Modified--
		if moved {
			otherDevice(v.Outputs)
		}
		v.SaveDir, v.Name = filepath.Dir(path), "a.bin"
		if err := m.preparePath(v, &engine.Source{Verify: func(context.Context, string) error { return nil }}); err != nil {
			t.Fatal(err)
		}
		if kept := v.FilePath == path && v.Downloaded == 2; kept == moved {
			t.Fatalf("设备号变了=%v，接着用=%v", moved, kept)
		}
	}
}

func TestTorrentOnRenumberedVolume(t *testing.T) {
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	selected := []string{"a", filepath.Join("b", "c")}
	for _, files := range [][]string{nil, selected} {
		v := &Task{FilePath: filepath.Join(t.TempDir(), "out"), Provider: share.Torrent, Tracking: true}
		if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
			t.Fatal(err)
		}
		view := v.Outputs
		otherDevice(v.Outputs)
		old := view[0].ID
		if err := m.preparePath(v, &engine.Source{RelativeFiles: files}); err != nil {
			t.Fatalf("同一个卷上的种子文件应能接着用：%v", err)
		}
		if view[0].ID != old {
			t.Fatal("不能改动界面拿着的旧切片")
		}
		if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
			t.Fatal(err)
		}
	}
}

// ExFAT 重新装载后文件编号全变，设备号可能碰巧没变。
func TestVolumeWithDriftingNumbers(t *testing.T) {
	drift := func(v *Task) {
		now, _ := identify(v.FilePath+partialExt, "", false)
		v.Outputs[0].ID = now.ID + "0"
	}
	for _, exfat := range []bool{false, true} {
		m, id, path, data := reopenHalfway(t, func(v *Task) { drift(v); v.Status = StatusPaused })
		old := idsDrift
		idsDrift = func(string) bool { return exfat }
		t.Cleanup(func() { idsDrift = old })
		before, err := os.ReadFile(path + partialExt)
		if err != nil {
			t.Fatal(err)
		}
		if err := m.Resume(id); err != nil {
			t.Fatal(err)
		}
		got := singleResult(t, m, id)
		if !exfat && got.Status != StatusFailed {
			t.Fatalf("编号固定的盘上，换进来的文件仍要报错：%s", got.Status)
		}
		if exfat {
			if got.Status != StatusCompleted || got.FilePath == path || got.Notice == "" {
				t.Fatalf("应另起新文件下完：%s %s %s", got.Status, got.Error, got.FilePath)
			}
			sameFile(t, got.FilePath, data)
		}
		if err := m.Remove(id, true); err != nil {
			t.Fatal(err)
		}
		sameFile(t, path+partialExt, before)
	}
}

func TestTorrentStartsOverWhenUnclear(t *testing.T) {
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	for _, files := range [][]string{nil, {"a", filepath.Join("b", "c")}} {
		dir := t.TempDir()
		v := &Task{ID: "x", Name: "out", SaveDir: dir, FilePath: filepath.Join(dir, "out"), Provider: share.Torrent, Tracking: true, LegacyBT: files != nil}
		if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
			t.Fatal(err)
		}
		old := filepath.Join(v.workingPath(), v.Outputs[0].Relative)
		if err := os.WriteFile(old, []byte("newer"), 0600); err != nil {
			t.Fatal(err)
		}
		otherDevice(v.Outputs)
		if err := m.preparePath(v, &engine.Source{RelativeFiles: files}); err != nil {
			t.Fatalf("应另起新文件：%v", err)
		}
		if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
			t.Fatal(err)
		}
		if v.FilePath == filepath.Join(dir, "out") || v.Notice == "" || v.LegacyBT || len(v.Outputs) != max(1, len(files)) {
			t.Fatalf("没有换新文件：%+v", v)
		}
		sameFile(t, old, []byte("newer"))
	}
}

// macOS 的 ExFAT、FAT：空文件用临时编号，有数据后才是固定编号。
func emptyFilesHavePlaceholders(t *testing.T) {
	real := fileID
	fileID = func(f *os.File, st os.FileInfo) string {
		id := real(f, st)
		if dev, _, ok := strings.Cut(id, ":"); ok && st.Size() == 0 {
			return dev + ":fffffffffffffffd"
		}
		return id
	}
	t.Cleanup(func() { fileID = real })
}

func TestDownloadWithPlaceholderNumbers(t *testing.T) {
	emptyFilesHavePlaceholders(t)
	m, id, path, data := reopenHalfway(t, func(*Task) {}) // 下到一半关掉，重新接上后设备号也变了
	got := singleResult(t, m, id)
	if got.Status != StatusCompleted || got.FilePath != path || got.Notice != "" {
		t.Fatalf("应接着原文件下完：%s %s %s %s", got.Status, got.Error, got.FilePath, got.Notice)
	}
	sameFile(t, path, data)

	srv := httptest.NewServer(&fileServer{data: data})
	defer srv.Close()
	got = singleResult(t, m, addURL(t, m, srv.URL+"/b.bin").ID)
	if got.Status != StatusCompleted || got.Notice != "" {
		t.Fatalf("普通下载应直接完成：%s %s", got.Status, got.Error)
	}
	sameFile(t, got.FilePath, data)
}

func TestTorrentWithPlaceholderNumbers(t *testing.T) {
	emptyFilesHavePlaceholders(t)
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	dir := t.TempDir()
	v := &Task{ID: "x", Name: "out", SaveDir: dir, FilePath: filepath.Join(dir, "out"), Provider: share.Torrent, Tracking: true}
	files := []string{"a", "empty"}
	if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
		t.Fatal(err)
	}
	h, err := os.OpenFile(filepath.Join(v.workingPath(), "a"), os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer h.Close()
	if _, err := h.Write([]byte("data")); err != nil {
		t.Fatal(err)
	}
	m.followFile(v, "a", h)
	if err := m.recordTorrent(v, false, &engine.OutputGuard{}); err != nil {
		t.Fatalf("自己写的文件应认得出：%v", err)
	}
	otherDevice(v.Outputs)
	if err := m.preparePath(v, &engine.Source{RelativeFiles: files}); err != nil || v.Notice != "" {
		t.Fatalf("应接着用原来的文件：%v %s", err, v.Notice)
	}
}

// 换进来的文件不能借 followFile 混进来：只看一直开着的句柄。
func TestReplacedFileIsNotFollowed(t *testing.T) {
	emptyFilesHavePlaceholders(t)
	dl := t.TempDir()
	m := newManager(t, t.TempDir(), dl, nil, func(s *config.Settings) { s.MaxAutoRetries = 0 })
	defer m.Close()
	tail := make(chan struct{})
	srv := httptest.NewServer(&fileServer{data: randBytes(4 << 20), tail: tail})
	defer srv.Close()
	id := addURL(t, m, srv.URL+"/a.bin").ID
	waitFor(t, "开始有进度", func() bool { g, _ := m.Get(id); return g.Downloaded > 256<<10 })
	part := filepath.Join(dl, "a.bin") + partialExt
	if err := os.Rename(part, part+".moved"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(part, []byte("mine"), 0600); err != nil {
		t.Fatal(err)
	}
	close(tail)
	if got := singleResult(t, m, id); got.Status != StatusFailed || !strings.Contains(got.Error, "已变动") {
		t.Fatalf("不能认领换进来的文件：%s %s", got.Status, got.Error)
	}
	if err := m.Remove(id, true); err != nil {
		t.Fatal(err)
	}
	sameFile(t, part, []byte("mine"))
}

// ExFAT 上系统给每个文件配一个 “._文件名”，不能因此不交付；别的文件仍要拦下。
func TestTorrentTreeAllowsAppleDouble(t *testing.T) {
	root := filepath.Join(t.TempDir(), "pack.pandl")
	put(t, filepath.Join(root, "b", "c"), []byte("data"))
	keep, _ := identify(root, filepath.Join("b", "c"), false)
	double := []byte("\x00\x05\x16\x07\x00\x02\x00\x00")
	put(t, filepath.Join(root, "._b"), double)
	put(t, filepath.Join(root, "b", "._c"), double)
	if err := checkTorrentTree(root, []OutputFile{keep}); err != nil {
		t.Fatal(err)
	}
	for name, body := range map[string][]byte{"._other": double, filepath.Join("b", "._c"): []byte("mine")} {
		put(t, filepath.Join(root, name), body)
		if err := checkTorrentTree(root, []OutputFile{keep}); err == nil {
			t.Fatalf("%s 不是系统配的文件，应当拦下", name)
		}
		os.Remove(filepath.Join(root, name))
	}
}

// 种子下载中途拔掉硬盘再接上，编号没变：登记的还是开始时的大小和时间，不能一直失败。
func TestTorrentPulledOutStartsOver(t *testing.T) {
	m := newManager(t, t.TempDir(), t.TempDir(), nil, nil)
	defer m.Close()
	for _, files := range [][]string{nil, {"a", filepath.Join("b", "c")}} {
		dir := t.TempDir()
		v := &Task{ID: "x", Name: "out", SaveDir: dir, FilePath: filepath.Join(dir, "out"), Provider: share.Torrent, Tracking: true}
		if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
			t.Fatal(err)
		}
		root := v.workingPath()
		old := filepath.Join(root, v.Outputs[0].Relative)
		if err := os.WriteFile(old, []byte("newer"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(root, root+".away"); err != nil {
			t.Fatal(err)
		}
		if err := m.recordTorrent(v, false, &engine.OutputGuard{}); err == nil {
			t.Fatal("硬盘不在，应当报错")
		}
		if err := os.Rename(root+".away", root); err != nil {
			t.Fatal(err)
		}
		if err := m.preparePath(v, &engine.Source{RelativeFiles: files}); err != nil || v.Notice == "" || v.workingPath() == root {
			t.Fatalf("应另起新文件：%v %s", err, v.Notice)
		}
		if err := m.prepareTorrent(context.Background(), v, files, nil); err != nil {
			t.Fatal(err)
		}
		sameFile(t, old, []byte("newer"))
	}
}
