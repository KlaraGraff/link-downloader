package panmobile

import (
	"encoding/json"
	"log"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"pandl/internal/fsutil"
	"pandl/internal/queue"
)

var containerID = regexp.MustCompile(`^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$`)

// iOS 更新 App 时可能给容器换一个编号（…/Application/<UUID>/…），保存过的绝对路径随之失效。
// 引擎启动前把队列和设置里的旧编号换成现在的。只改路径，其余字段原样保留；
// 读不懂的文件不动，留给队列按损坏处理。
func relocateSavedPaths(dataDir, downloadDir string) {
	rewriteSaved(filepath.Join(dataDir, "settings.json"), func(settings map[string]json.RawMessage) bool {
		return relocateFields(settings, downloadDir, "downloadDir")
	})
	rewriteSaved(filepath.Join(dataDir, "tasks.json"), func(saved map[string]json.RawMessage) bool {
		var tasks []json.RawMessage
		if json.Unmarshal(saved["tasks"], &tasks) != nil {
			return false
		}
		changed := false
		for i, raw := range tasks {
			var task map[string]json.RawMessage
			if json.Unmarshal(raw, &task) != nil || !relocateFields(task, downloadDir, "saveDir", "filePath", "root") {
				continue
			}
			if data, err := json.Marshal(task); err == nil {
				tasks[i], changed = data, true
			}
		}
		if !changed {
			return false
		}
		data, err := json.Marshal(tasks)
		saved["tasks"] = data
		return err == nil
	})
}

func rewriteSaved(path string, change func(map[string]json.RawMessage) bool) {
	raw, err := queue.ReadSaved(path) // 被强制结束后，最近的修改还在日志里：合并好再换路径
	if err != nil {
		return
	}
	var saved map[string]json.RawMessage
	if json.Unmarshal(raw, &saved) != nil || saved == nil || !change(saved) {
		return
	}
	data, err := json.Marshal(saved)
	if err == nil {
		err = fsutil.WriteFileAtomic(path, data)
	}
	if err != nil {
		log.Printf("更新保存位置失败：%v", err)
	}
}

func relocateFields(fields map[string]json.RawMessage, current string, names ...string) bool {
	changed := false
	for _, name := range names {
		var path string
		if json.Unmarshal(fields[name], &path) != nil {
			continue
		}
		moved := relocate(path, current)
		if moved == path {
			continue
		}
		if data, err := json.Marshal(moved); err == nil {
			fields[name], changed = data, true
		}
	}
	return changed
}

// relocate 只在 path 和 current 除容器编号外前半段完全相同时才改，其他路径原样返回。
func relocate(path, current string) string {
	if !filepath.IsAbs(path) {
		return path
	}
	now := strings.Split(filepath.Clean(current), "/")
	old := strings.Split(strings.TrimPrefix(filepath.Clean(path), "/private"), "/")
	container := -1
	for i, part := range now {
		if containerID.MatchString(part) {
			container = i // 模拟器的路径里前面还有设备编号，容器编号是最后一个
		}
	}
	skip := 0
	if len(now) > 1 && now[1] == "private" {
		skip = 1
	}
	at := container - skip
	if container < 0 || len(old) <= at || !containerID.MatchString(old[at]) || old[at] == now[container] ||
		!slices.Equal(old[1:at], now[1+skip:container]) {
		return path
	}
	return strings.Join(append(slices.Clone(now[:container+1]), old[at+1:]...), "/")
}
