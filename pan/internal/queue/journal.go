package queue

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"pandl/internal/fsutil"
)

// 任务多时，每次都重写整份 tasks.json，写盘量随任务数的平方增长。列表超过 journalMin 以后，
// 平时只把变了的几行追加到 tasks.json.journal-<编号>，追加的总量超过整份时才重写一次。
//
//   - 每条记录一行：校验码、空格、JSON。追加后同样刷盘，flush 返回时已在磁盘上。
//   - 编号写在 tasks.json 里，每次整份重写都换新的：日志只对写着它编号的那份有效，不会用错。
//   - 写到一半被强制结束，只有最后一行不完整，读的时候丢掉它（那次 flush 还没有返回成功）。
//   - 追加出过错，下一次整份重写，不在坏的一行后面接着写。正常退出时写整份，不留日志。
const journalKey = "journal"

var journalMin = 64 << 10

type journalRecord struct {
	Set      []json.RawMessage `json:"set,omitempty"`      // 新增或变了的任务
	Gone     []string          `json:"gone,omitempty"`     // 移除的任务
	Cleanups json.RawMessage   `json:"cleanups,omitempty"` // 变了才有，整份替换
}

// savedList 是一份要存盘的任务列表，rows 和 ids 一一对应。
type savedList struct {
	ids      []string
	rows     []json.RawMessage
	cleanups json.RawMessage
}

func (s *savedList) encode(journal string) []byte {
	var b bytes.Buffer
	b.WriteString(`{"tasks":[`)
	for i, row := range s.rows {
		if i > 0 {
			b.WriteByte(',')
		}
		b.Write(row)
	}
	b.WriteByte(']')
	if string(s.cleanups) != "[]" {
		b.WriteString(`,"cleanups":`)
		b.Write(s.cleanups)
	}
	if journal != "" {
		fmt.Fprintf(&b, `,"%s":"%s"`, journalKey, journal)
	}
	b.WriteByte('}')
	return b.Bytes()
}

// taskJournal 记着磁盘上现在是什么。由 Manager.saveMu 保护。
type taskJournal struct {
	id      string // 空：下一次写整份
	base    int64  // tasks.json 的大小
	size    int64  // 日志的大小
	list    *savedList
	cleaned bool // 以前留下的日志已经删了
}

func journalPath(path, id string) string { return path + ".journal-" + id }

func (j *taskJournal) write(path string, s *savedList) error {
	if line, ok := j.changes(path, s); ok {
		if len(line) > 0 {
			if err := j.append(path, line); err != nil {
				j.id = ""
				return err
			}
		}
		j.list = s
		return nil
	}
	return j.writeWhole(path, s, true)
}

// writeWhole 整份重写。不带 journal 的文件和原来的格式完全一样。
func (j *taskJournal) writeWhole(path string, s *savedList, journal bool) error {
	j.id = ""
	data, id := s.encode(""), ""
	if journal && len(data) > journalMin {
		id = newID()
		data = s.encode(id)
	}
	if err := fsutil.WriteFileAtomic(path, data); err != nil {
		return err
	}
	// 新的一份已经换上，旧日志都不再有效。
	if !j.cleaned || j.size > 0 {
		j.cleaned = eachJournal(path, func(old, _ string) error { return os.Remove(old) }) == nil
	}
	j.id, j.base, j.size, j.list = id, int64(len(data)), 0, nil
	if id != "" { // 列表小时不用留着比较
		j.list = s
	}
	return nil
}

// changes 算出和磁盘上相比变了什么。ok 为 false 时要整份重写。
func (j *taskJournal) changes(path string, s *savedList) (line []byte, ok bool) {
	if j.id == "" {
		return nil, false
	}
	if st, err := os.Stat(path); err != nil || st.Size() != j.base {
		return nil, false
	}
	old := make(map[string]json.RawMessage, len(j.list.ids))
	for i, id := range j.list.ids {
		old[id] = j.list.rows[i]
	}
	var rec journalRecord
	var added []string
	kept := make(map[string]bool, len(s.ids))
	for i, id := range s.ids {
		kept[id] = true
		row, had := old[id]
		if !had {
			added = append(added, id)
		}
		if !had || !bytes.Equal(row, s.rows[i]) {
			rec.Set = append(rec.Set, s.rows[i])
		}
	}
	order := make([]string, 0, len(s.ids))
	for _, id := range j.list.ids {
		if kept[id] {
			order = append(order, id)
		} else {
			rec.Gone = append(rec.Gone, id)
		}
	}
	if !slices.Equal(append(order, added...), s.ids) { // 读回时新任务都接在最后
		return nil, false
	}
	if !bytes.Equal(j.list.cleanups, s.cleanups) {
		rec.Cleanups = s.cleanups
	}
	if rec.Set == nil && rec.Gone == nil && rec.Cleanups == nil {
		return nil, true
	}
	data, err := json.Marshal(rec)
	if err != nil {
		return nil, false
	}
	line = fmt.Appendf(nil, "%08x %s\n", crc32.ChecksumIEEE(data), data)
	return line, j.size+int64(len(line)) <= j.base
}

func (j *taskJournal) append(path string, line []byte) error {
	flag := os.O_WRONLY | os.O_APPEND
	if j.size == 0 {
		flag |= os.O_CREATE | os.O_EXCL
	}
	f, err := os.OpenFile(journalPath(path, j.id), flag, 0o600)
	if err != nil {
		return err
	}
	j.size += int64(len(line)) // 没写成也算：下次整份重写后要删掉它
	_, err = f.Write(line)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

func eachJournal(path string, do func(file, id string) error) error {
	entries, err := os.ReadDir(filepath.Dir(path))
	for _, e := range entries {
		if id, ok := strings.CutPrefix(e.Name(), filepath.Base(journalPath(path, ""))); ok {
			err = errors.Join(err, do(journalPath(path, id), id))
		}
	}
	return err
}

// ReadSaved 读出存盘文件，tasks.json 已经合并好日志里的修改。只在启动时、存盘之前用：遇到损坏会把日志另存。
func ReadSaved(path string) ([]byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if !json.Valid(raw) { // 整份读不懂，不知道日志是不是它的：改名留着，下次存盘时不删
		if err := eachJournal(path, func(old, id string) error { return os.Rename(old, path+".broken-"+id) }); err != nil {
			return nil, fmt.Errorf("无法备份损坏的文件：%w", err)
		}
	}
	var obj map[string]json.RawMessage
	var id string
	var rows []json.RawMessage
	if json.Unmarshal(raw, &obj) != nil || json.Unmarshal(obj[journalKey], &id) != nil || id == "" ||
		id != filepath.Base(id) || json.Unmarshal(obj["tasks"], &rows) != nil {
		return raw, nil
	}
	lines, err := os.ReadFile(journalPath(path, id))
	if errors.Is(err, fs.ErrNotExist) { // 整份写好以后还没有修改
		return raw, nil
	}
	if err != nil {
		return nil, err
	}
	at := make(map[string]int, len(rows))
	rowID := func(row json.RawMessage) string {
		var t struct {
			ID string `json:"id"`
		}
		_ = json.Unmarshal(row, &t)
		return t.ID
	}
	for i, row := range rows {
		at[rowID(row)] = i
	}
	for rest := lines; len(rest) > 0; {
		line, next, _ := bytes.Cut(rest, []byte("\n"))
		rec, ok := parseRecord(line)
		if !ok {
			// 只有最后一行不完整是被强制结束时的正常情况。中间坏了，后面的不能跳着用，原件留一份。
			if len(next) > 0 {
				log.Print("任务列表的修改记录有损坏，只恢复到损坏之前")
				if err := fsutil.WriteFileAtomic(path+".broken-"+id, lines); err != nil {
					return nil, fmt.Errorf("无法备份损坏的文件：%w", err)
				}
			}
			break
		}
		for _, id := range rec.Gone {
			if i, ok := at[id]; ok {
				rows[i] = nil
				delete(at, id)
			}
		}
		for _, row := range rec.Set {
			id := rowID(row)
			if i, ok := at[id]; ok {
				rows[i] = row
			} else {
				at[id] = len(rows)
				rows = append(rows, row)
			}
		}
		if rec.Cleanups != nil {
			obj["cleanups"] = rec.Cleanups
		}
		rest = next
	}
	rows = slices.DeleteFunc(rows, func(row json.RawMessage) bool { return row == nil })
	if obj["tasks"], err = json.Marshal(rows); err != nil {
		return nil, err
	}
	delete(obj, journalKey)
	return json.Marshal(obj)
}

func parseRecord(line []byte) (rec journalRecord, ok bool) {
	sum, data, _ := bytes.Cut(line, []byte(" "))
	ok = string(sum) == fmt.Sprintf("%08x", crc32.ChecksumIEEE(data)) && json.Unmarshal(data, &rec) == nil
	return rec, ok
}
