package queue

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"pandl/internal/config"
	"pandl/internal/engine"
	"pandl/internal/share"
)

type btResolver struct {
	hold  chan struct{} // 取消后还要等多久才收尾
	wrote chan struct{}
	seen  atomic.Int64
}

func (r *btResolver) Resolve(context.Context, json.RawMessage, bool) (*engine.Source, error) {
	return &engine.Source{RelativeFiles: []string{"a.bin", "b.bin"}, Size: 2000, FileName: "pack", Fetch: func(ctx context.Context, path string, report func(engine.FetchProgress)) error {
		g := engine.FetchGuard(ctx)
		st, err := os.Stat(filepath.Join(path, "a.bin"))
		if err != nil {
			return err
		}
		r.seen.Store(st.Size())
		h, err := os.OpenFile(filepath.Join(path, "a.bin"), os.O_RDWR, 0)
		if err != nil {
			return err
		}
		defer h.Close()
		g.BeginWrite("a.bin")
		h.WriteAt(make([]byte, 1000), 0)
		report(engine.FetchProgress{Done: 1000, Size: 2000, Received: 1000})
		select {
		case r.wrote <- struct{}{}:
		default:
		}
		<-ctx.Done()
		if r.hold != nil {
			<-r.hold
		}
		return ctx.Err()
	}}, nil
}

func btStart(t *testing.T, dataDir, dl string, r *btResolver) (*Manager, string) {
	m := newManager(t, dataDir, dl, nil, nil)
	m.Register(share.Torrent, r)
	v, err := m.Add(AddRequest{Provider: share.Torrent, Source: json.RawMessage(`{}`), Name: "pack", NameFixed: true, Size: 2000})
	if err != nil {
		t.Fatal(err)
	}
	<-r.wrote
	return m, v.ID
}

func copyTasks(t *testing.T, m *Manager) string {
	b, err := os.ReadFile(m.tasksPath())
	if err != nil {
		t.Fatal(err)
	}
	d := t.TempDir()
	if err := os.WriteFile(filepath.Join(d, "tasks.json"), b, 0600); err != nil {
		t.Fatal(err)
	}
	return d
}

func btReopen(t *testing.T, dir, dl, id string, pauseFirst bool) (TaskView, int64) {
	r := &btResolver{wrote: make(chan struct{}, 1)}
	m, err := New(Options{DataDir: dir, Defaults: config.Defaults(dl)})
	if err != nil {
		t.Fatal(err)
	}
	m.Register(share.Torrent, r)
	if pauseFirst {
		m.Pause(id)
	}
	m.Resume(id)
	m.Start()
	defer m.Close()
	waitFor(t, "refetch", func() bool { return len(r.wrote) > 0 || status(m, id) == StatusFailed })
	g, _ := m.Get(id)
	return g, r.seen.Load()
}

func TestTorrentKilledWhilePausing(t *testing.T) {
	dl := t.TempDir()
	r := &btResolver{hold: make(chan struct{}), wrote: make(chan struct{}, 1)}
	m, id := btStart(t, t.TempDir(), dl, r)
	defer m.Close()
	m.PauseForSystem()
	time.Sleep(600 * time.Millisecond)
	dir := copyTasks(t, m) // 进程这时被结束，留下的就是这份记录
	close(r.hold)
	waitFor(t, "paused", func() bool { return status(m, id) == StatusPaused })
	g, seen := btReopen(t, dir, dl, id, false)
	if seen != 1000 || g.Notice != "" {
		t.Fatalf("progress thrown away: path=%s existing=%d notice=%s err=%s", g.FilePath, seen, g.Notice, g.Error)
	}
}

// 收尾很快，但第二次存盘要再等 saveInterval，也可能在这之间被结束。
func TestTorrentKilledJustAfterPause(t *testing.T) {
	dl := t.TempDir()
	r := &btResolver{wrote: make(chan struct{}, 1)}
	m, id := btStart(t, t.TempDir(), dl, r)
	defer m.Close()
	time.Sleep(700 * time.Millisecond) // 等存盘空闲
	m.PauseForSystem()
	time.Sleep(100 * time.Millisecond)
	st := status(m, id)
	dir := copyTasks(t, m)
	g, seen := btReopen(t, dir, dl, id, false)
	if seen != 1000 || g.Notice != "" {
		t.Fatalf("memory=%s 100ms after pause; reopened: path=%s existing=%d notice=%s", st, g.FilePath, seen, g.Notice)
	}
}

func TestTorrentCrashThenPauseAndResume(t *testing.T) {
	for _, pause := range []bool{false, true} {
		dl := t.TempDir()
		r := &btResolver{wrote: make(chan struct{}, 1)}
		m, id := btStart(t, t.TempDir(), dl, r)
		time.Sleep(600 * time.Millisecond)
		dir := copyTasks(t, m)
		g, seen := btReopen(t, dir, dl, id, pause)
		m.Close()
		if seen != 1000 || g.Notice != "" {
			t.Errorf("pauseFirst=%v: progress thrown away: path=%s existing=%d notice=%s", pause, g.FilePath, seen, g.Notice)
		}
	}
}

// 连续两次异常退出后要手动继续，进度同样保留。
func TestTorrentTwoCrashesKeepProgress(t *testing.T) {
	dl := t.TempDir()
	r := &btResolver{wrote: make(chan struct{}, 1)}
	m, id := btStart(t, t.TempDir(), dl, r)
	time.Sleep(600 * time.Millisecond)
	dir := copyTasks(t, m)
	m.Close()
	b, err := os.ReadFile(filepath.Join(dir, "tasks.json"))
	if err != nil {
		t.Fatal(err)
	}
	b = bytes.Replace(b, []byte(`"tracking":true`), []byte(`"crashes":1,"tracking":true`), 1)
	if err := os.WriteFile(filepath.Join(dir, "tasks.json"), b, 0600); err != nil {
		t.Fatal(err)
	}
	if g, seen := btReopen(t, dir, dl, id, false); seen != 1000 || g.Notice != "" {
		t.Fatalf("progress thrown away: existing=%d notice=%s", seen, g.Notice)
	}
}
