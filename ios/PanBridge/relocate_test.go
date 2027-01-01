package panmobile

import (
	"bytes"
	"encoding/json"
	"fmt"
	"hash/crc32"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"pandl/internal/config"
	"pandl/internal/provider/direct"
	"pandl/internal/queue"
	"pandl/internal/testiso"
)

func TestMain(m *testing.M) {
	os.Exit(testiso.RunMain(m))
}

const (
	oldID = "11111111-2222-3333-4444-555555555555"
	newID = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
)

type lines struct {
	mu  sync.Mutex
	all []string
}

func (l *lines) OnLine(line string) { l.mu.Lock(); l.all = append(l.all, line); l.mu.Unlock() }

// 等编号为 id 的回复。
func (l *lines) reply(t *testing.T, id int, result any) {
	t.Helper()
	waitUntil(t, fmt.Sprintf("回复 %d", id), func() bool {
		l.mu.Lock()
		defer l.mu.Unlock()
		for _, line := range l.all {
			var r struct {
				ID     int             `json:"id"`
				Result json.RawMessage `json:"result"`
			}
			if json.Unmarshal([]byte(line), &r) == nil && r.ID == id {
				return json.Unmarshal(r.Result, result) == nil
			}
		}
		return false
	})
}

func waitUntil(t *testing.T, what string, done func() bool) {
	t.Helper()
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		if done() {
			return
		}
	}
	t.Fatalf("等待超时：%s", what)
}

// App 更新后容器换了编号：下到一半的任务接着下完，新任务的默认目录也跟着换。
func TestUnfinishedTaskSurvivesContainerMove(t *testing.T) {
	want := make([]byte, 16<<20)
	rand.New(rand.NewSource(1)).Read(want)
	var mu sync.Mutex
	slow, served := true, 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(counting{w, func(n int) {
			mu.Lock()
			served += n
			nap := slow
			mu.Unlock()
			if nap {
				time.Sleep(5 * time.Millisecond)
			}
		}}, r, "a.bin", time.Time{}, bytes.NewReader(want))
	}))
	defer srv.Close()

	apps := filepath.Join(t.TempDir(), "Containers/Data/Application")
	dirs := func(id string) (data, download string) {
		return filepath.Join(apps, id, "Library/Application Support/pan"), filepath.Join(apps, id, "Documents/下载/网盘")
	}
	data, download := dirs(oldID)
	m, err := queue.New(queue.Options{DataDir: data, Defaults: config.Defaults(download)})
	if err != nil {
		t.Fatal(err)
	}
	m.Register(direct.ProviderID, direct.New(m.Client()))
	if _, err := m.UpdateSettings(m.Settings()); err != nil { // 改过设置以后，默认目录也存成了绝对路径
		t.Fatal(err)
	}
	m.Start()
	src, name, _ := direct.Encode(srv.URL + "/a.bin")
	v, err := m.Add(queue.AddRequest{Provider: direct.ProviderID, Source: src, Name: name, Size: -1,
		Root: download, SaveDir: filepath.Join(download, "合集")})
	if err != nil {
		t.Fatal(err)
	}
	waitUntil(t, "开始有进度", func() bool { g, _ := m.Get(v.ID); return g.Downloaded > 1<<20 })
	_ = m.Pause(v.ID)
	waitUntil(t, "已暂停", func() bool { g, _ := m.Get(v.ID); return g.Status == queue.StatusPaused })
	paused, _ := m.Get(v.ID)
	m.Close()

	if err := os.Rename(filepath.Join(apps, oldID), filepath.Join(apps, newID)); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	slow, served = false, 0
	mu.Unlock()

	data, download = dirs(newID)
	out := new(lines)
	if err := Start(data, download, "test", strings.Repeat("00", 32), out); err != nil {
		t.Fatal(err)
	}
	defer Stop()
	var settings config.Settings
	_ = Send(`{"id":1,"method":"getSettings"}`)
	out.reply(t, 1, &settings)
	if settings.DownloadDir != download {
		t.Errorf("默认目录还是旧的：%s", settings.DownloadDir)
	}
	_ = Send(`{"id":2,"method":"resume","params":{"id":"` + v.ID + `"}}`)
	var got queue.TaskView
	id := 2
	waitUntil(t, "下载结束", func() bool {
		id++
		_ = Send(fmt.Sprintf(`{"id":%d,"method":"listTasks"}`, id))
		var tasks []queue.TaskView
		out.reply(t, id, &tasks)
		if len(tasks) == 1 {
			got = tasks[0]
		}
		return got.Status == queue.StatusCompleted || got.Status == queue.StatusFailed
	})
	if path := filepath.Join(download, "合集", "a.bin"); got.FilePath != path || got.Status != queue.StatusCompleted {
		t.Fatalf("没有接着下完：%+v", got)
	}
	if file, err := os.ReadFile(got.FilePath); err != nil || !bytes.Equal(file, want) {
		t.Fatalf("文件不对：%v", err)
	}
	mu.Lock()
	defer mu.Unlock()
	if max := len(want) - int(paused.Downloaded) + 1<<20; served > max {
		t.Errorf("重新下载了 %d 字节，最多应该是 %d", served, max)
	}
}

type counting struct {
	http.ResponseWriter
	wrote func(int)
}

func (c counting) Write(p []byte) (int, error) {
	n, err := c.ResponseWriter.Write(p)
	c.wrote(n)
	return n, err
}

func TestRelocateOnlyChangesTheContainerID(t *testing.T) {
	const device = "/var/mobile/Containers/Data/Application/"
	const simulator = "/Users/me/Devices/99999999-2222-3333-4444-555555555555/data/Containers/Data/Application/"
	for _, c := range []struct{ path, current, want string }{
		{device + oldID + "/Documents/网盘/a", device + newID + "/Documents/网盘", device + newID + "/Documents/网盘/a"},
		{device + oldID + "/Documents/网盘", device + newID + "/Documents/网盘", device + newID + "/Documents/网盘"},
		{"/private" + device + oldID + "/x", device + newID + "/Documents", device + newID + "/x"},
		{device + oldID + "/x", "/private" + device + newID + "/Documents", "/private" + device + newID + "/x"},
		{simulator + oldID + "/x", simulator + newID + "/Documents", simulator + newID + "/x"},
		// 以下都要原样保留
		{device + newID + "/x", device + newID + "/Documents", device + newID + "/x"},
		{"/var/mobile/Containers/Shared/AppGroup/" + oldID + "/x", device + newID + "/Documents", "/var/mobile/Containers/Shared/AppGroup/" + oldID + "/x"},
		{device + "folder/x", device + newID + "/Documents", device + "folder/x"},
		{device + oldID + "/x", "/Users/me/Downloads", device + oldID + "/x"},
		{"relative/x", device + newID + "/Documents", "relative/x"},
		{"", device + newID + "/Documents", ""},
	} {
		if got := relocate(c.path, c.current); got != c.want {
			t.Errorf("relocate(%q, %q) = %q，应为 %q", c.path, c.current, got, c.want)
		}
	}
}

func TestRelocateKeepsEverythingElse(t *testing.T) {
	dir := t.TempDir()
	current := "/var/mobile/Containers/Data/Application/" + newID + "/Documents"
	old := strings.Replace(current, newID, oldID, 1)
	tasks := filepath.Join(dir, "tasks.json")
	read := func() string { b, _ := os.ReadFile(tasks); return string(b) }

	save := `{"cleanups":[{"provider":"p","source":{"n":12345678901234567890}}],"later":1,"tasks":[` +
		`{"id":"a","saveDir":"` + old + `","filePath":"` + old + `/a","root":"` + old + `","size":9007199254740993,"later":{"x":[1.50]}},` +
		`"bad",{"id":"b","saveDir":7}]}`
	_ = os.WriteFile(tasks, []byte(save), 0o600)
	relocateSavedPaths(dir, current)
	var got, want any
	decode := func(s string, v *any) {
		d := json.NewDecoder(strings.NewReader(s))
		d.UseNumber()
		if err := d.Decode(v); err != nil {
			t.Fatal(err)
		}
	}
	decode(read(), &got)
	decode(strings.ReplaceAll(save, oldID, newID), &want)
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("改动了别的内容：\n%v\n%v", got, want)
	}

	// 被强制结束后，最近的修改还在日志里：换路径时不能丢。
	record := `{"set":[{"id":"b","saveDir":"` + old + `","status":"running"}]}`
	line := fmt.Sprintf("%08x %s\n", crc32.ChecksumIEEE([]byte(record)), record)
	_ = os.WriteFile(tasks, []byte(`{"tasks":[{"id":"a","saveDir":"`+old+`"},{"id":"b","saveDir":"`+old+`","status":"queued"}],"journal":"x1"}`), 0o600)
	_ = os.WriteFile(tasks+".journal-x1", []byte(line), 0o600)
	relocateSavedPaths(dir, current)
	if got := read(); strings.Contains(got, oldID) || !strings.Contains(got, "running") || strings.Contains(got, "journal") {
		t.Errorf("日志里的修改没有合并：%s", got)
	}

	// 已经是现在的位置、读不懂的文件：一个字节都不改。
	for _, text := range []string{read(), `{"tasks":[{"saveDir":"` + old, `[]`, `null`, `{"tasks":{}}`} {
		_ = os.WriteFile(tasks, []byte(text), 0o600)
		relocateSavedPaths(dir, current)
		if read() != text {
			t.Errorf("不该改：%s", text)
		}
	}
}
