package queue

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"pandl/internal/engine"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func smallJournal(t *testing.T) {
	old := journalMin
	journalMin = 0
	t.Cleanup(func() { journalMin = old })
}

func savedRows(names ...string) *savedList {
	s := &savedList{cleanups: json.RawMessage("[]")}
	for _, n := range names {
		id, _, _ := strings.Cut(n, "=")
		s.ids = append(s.ids, id)
		s.rows = append(s.rows, json.RawMessage(fmt.Sprintf(`{"id":%q,"name":%q}`, id, n+strings.Repeat("长", 20))))
	}
	return s
}

func mustWrite(t *testing.T, j *taskJournal, path string, s *savedList) {
	t.Helper()
	if err := j.write(path, s); err != nil {
		t.Fatal(err)
	}
}

func sameSaved(t *testing.T, path string, want *savedList) {
	t.Helper()
	raw, err := ReadSaved(path)
	if err != nil {
		t.Fatal(err)
	}
	var got, exp struct{ Tasks, Cleanups []map[string]any }
	if json.Unmarshal(raw, &got) != nil || json.Unmarshal(want.encode(""), &exp) != nil {
		t.Fatalf("读不懂：%s", raw)
	}
	if len(got.Cleanups)+len(exp.Cleanups) == 0 {
		got.Cleanups = exp.Cleanups
	}
	if !reflect.DeepEqual(got, exp) {
		t.Fatalf("读回的不一样：\n%v\n%v", got, exp)
	}
}

func journals(t *testing.T, path string) []string {
	t.Helper()
	found, err := filepath.Glob(path + ".journal-*")
	if err != nil {
		t.Fatal(err)
	}
	return found
}

// 每一步都按“这时被强制结束”读一遍；日志的最后一行断在任何一个字节，都读回上一步的完整内容。
func TestJournalKilledAtEveryByte(t *testing.T) {
	smallJournal(t)
	path := filepath.Join(t.TempDir(), "tasks.json")
	j := &taskJournal{}
	cleaning := savedRows("a=2", "c", "d", "e", "f")
	cleaning.cleanups = json.RawMessage(`[{"provider":"p","source":1}]`)
	steps := []*savedList{
		savedRows("a", "b", "c", "d", "e", "f"), savedRows("a=1", "b", "c", "d", "e", "f"), savedRows("a=1", "c", "d", "e", "f"),
		cleaning, savedRows("a=3", "c", "d", "e", "f", "g"), savedRows("g", "a=3"), savedRows(),
	}
	appended := 0
	for i, s := range steps {
		before := j.size
		mustWrite(t, j, path, s)
		sameSaved(t, path, s)
		if j.size <= before {
			continue // 整份重写：改名是原子的
		}
		appended++
		file := journalPath(path, j.id)
		whole, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		for n := int(before); n < len(whole)-1; n++ { // 只缺换行时内容已经完整
			if err := os.WriteFile(file, whole[:n], 0o600); err != nil {
				t.Fatal(err)
			}
			sameSaved(t, path, steps[i-1])
		}
		if err := os.WriteFile(file, append(whole[:before:before], make([]byte, len(whole)-int(before))...), 0o600); err != nil {
			t.Fatal(err)
		}
		sameSaved(t, path, steps[i-1]) // 断电后文件变长了，内容还是零
		if err := os.WriteFile(file, whole, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if appended < 3 {
		t.Fatalf("只追加了 %d 次，没有测到", appended)
	}
}

func TestJournalBelongsToOneSnapshot(t *testing.T) {
	smallJournal(t)
	path := filepath.Join(t.TempDir(), "tasks.json")
	j := &taskJournal{}
	first, second := savedRows("a", "b", "c", "d"), savedRows("a=1", "b", "c", "d")
	mustWrite(t, j, path, first)
	mustWrite(t, j, path, second)
	stale := journals(t, path)
	if len(stale) != 1 {
		t.Fatalf("没有用日志：%v", stale)
	}
	kept, _ := os.ReadFile(stale[0])
	// 换上新的一份以后、删掉旧日志之前被强制结束。
	if err := j.writeWhole(path, first, true); err != nil {
		t.Fatal(err)
	}
	if left := journals(t, path); len(left) != 0 {
		t.Fatalf("旧日志没删：%v", left)
	}
	if err := os.WriteFile(stale[0], kept, 0o600); err != nil {
		t.Fatal(err)
	}
	sameSaved(t, path, first)
	// 重新打开后第一次存盘写整份，并清掉留下的。
	mustWrite(t, &taskJournal{}, path, second)
	sameSaved(t, path, second)
	if left := journals(t, path); len(left) != 0 {
		t.Fatalf("旧日志没删：%v", left)
	}
}

func TestJournalFailuresAndDamage(t *testing.T) {
	smallJournal(t)
	path := filepath.Join(t.TempDir(), "tasks.json")
	j := &taskJournal{}
	rest := []string{"b", "c", "d", "e", "f", "g", "h", "i"}
	a, b, c := savedRows(append([]string{"a"}, rest...)...), savedRows(append([]string{"a=1"}, rest...)...), savedRows(append([]string{"a=2"}, rest...)...)
	mustWrite(t, j, path, a)
	if err := os.Mkdir(journalPath(path, j.id), 0o700); err != nil {
		t.Fatal(err)
	}
	if j.write(path, b) == nil {
		t.Fatal("没写成却返回成功")
	}
	mustWrite(t, j, path, b) // 再试时整份重写
	sameSaved(t, path, b)

	// tasks.json 被删掉或换掉：不能只往日志里写。
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	mustWrite(t, j, path, c)
	sameSaved(t, path, c)

	mustWrite(t, j, path, a)
	mustWrite(t, j, path, b)
	mustWrite(t, j, path, a)
	mustWrite(t, j, path, b)
	file := journalPath(path, j.id)
	raw, err := os.ReadFile(file)
	if err != nil || bytes.Count(raw, []byte("\n")) < 2 {
		t.Fatalf("日志不够两行：%v %s", err, raw)
	}
	raw[20] ^= 1
	if err := os.WriteFile(file, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadSaved(path); err != nil {
		t.Fatal(err)
	}
	if kept, err := os.ReadFile(path + ".broken-" + j.id); err != nil || !bytes.Equal(kept, raw) {
		t.Fatalf("损坏的日志没有备份：%v", err)
	}

	// 整份本身坏了：日志也留一份，之后存盘不能把它删掉。
	if err := os.WriteFile(path, []byte(`{"tasks":[`), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(path + ".broken-" + j.id)
	if _, err := ReadSaved(path); err != nil {
		t.Fatal(err)
	}
	mustWrite(t, &taskJournal{}, path, a)
	if kept, err := os.ReadFile(path + ".broken-" + j.id); err != nil || !bytes.Equal(kept, raw) {
		t.Fatalf("整份损坏时日志没有留下：%v", err)
	}
}

type startProbe struct{ check func(json.RawMessage) }

func (p startProbe) Resolve(_ context.Context, source json.RawMessage, _ bool) (*engine.Source, error) {
	p.check(source)
	return &engine.Source{Size: 3, Fetch: func(_ context.Context, path string, _ func(engine.FetchProgress)) error {
		return os.WriteFile(path, []byte("new"), 0o600)
	}}, nil
}

// 任务多时，开始一个任务不重写整份；开始解析之前，磁盘上仍然已经记成“正在运行”。
func TestManyTasksStartWithoutRewriting(t *testing.T) {
	const count, paused = 340, 300
	dir, out := t.TempDir(), t.TempDir()
	path := filepath.Join(dir, "tasks.json")
	var rows []string
	for i := range count {
		state := "queued"
		if i < paused {
			state = "paused"
		}
		rows = append(rows, fmt.Sprintf(`{"id":"t%d","provider":"xfer","source":"t%d","name":"%s%d.bin","saveDir":%q,"size":3,"status":%q,"state":{"size":-1}}`, i, i, strings.Repeat("长", 30), i, out, state))
	}
	if err := os.WriteFile(path, []byte(`{"tasks":[`+strings.Join(rows, ",")+`]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	m, err := New(Options{DataDir: dir, Defaults: defaultsFor(out)})
	if err != nil {
		t.Fatal(err)
	}
	bases := map[int64]bool{}
	problems := make(chan string, count)
	m.Register("xfer", startProbe{func(source json.RawMessage) {
		m.saveMu.Lock() // 读的时候不让它换文件
		defer m.saveMu.Unlock()
		if st, err := os.Stat(path); err == nil {
			bases[st.ModTime().UnixNano()] = true
		}
		raw, err := ReadSaved(path)
		var saved struct{ Tasks []Task }
		if err != nil || json.Unmarshal(raw, &saved) != nil || len(saved.Tasks) != count {
			problems <- fmt.Sprintf("读不回：%v", err)
			return
		}
		for _, s := range saved.Tasks {
			if string(s.Source) == string(source) && s.Status != StatusRunning {
				problems <- fmt.Sprintf("%s 开始解析时还没记下：%s", source, s.Status)
			}
		}
	}})
	m.Start()
	done := func() (n int) {
		for _, v := range m.List() {
			if v.Status == StatusCompleted {
				n++
			}
		}
		return n
	}
	for deadline := time.Now().Add(40 * time.Second); done() < count-paused && time.Now().Before(deadline); {
		time.Sleep(20 * time.Millisecond)
	}
	if n := done(); n != count-paused {
		t.Fatalf("只下完 %d 个", n)
	}
	m.Close()
	close(problems)
	for p := range problems {
		t.Error(p)
	}
	if len(bases) > 5 {
		t.Errorf("整份重写了 %d 次", len(bases))
	}
	// 正常退出后是一份完整的文件，旧版本也能直接读。
	raw, err := os.ReadFile(path)
	if err != nil || bytes.Contains(raw, []byte(`"journal"`)) || bytes.Count(raw, []byte(`"completed"`)) != count-paused || len(journals(t, path)) != 0 {
		t.Errorf("退出后不是一份完整的文件：%v", err)
	}
}
