// Copy into a disposable pan/internal/queue alongside its isolation TestMain.
package queue

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"pandl/internal/fsutil"
)

func BenchmarkPerf(b *testing.B) {
	for _, n := range []int{0, 1000, 10000} {
		b.Run(fmt.Sprint(n), func(b *testing.B) {
			dir := b.TempDir()
			rel, err := filepath.Rel(os.TempDir(), dir)
			if err != nil || rel == "." || strings.HasPrefix(rel, "..") {
				b.Fatal("expected temporary root")
			}
			opts := Options{DataDir: dir, Defaults: defaultsFor(dir)}
			m, err := New(opts)
			if err != nil {
				b.Fatal(err)
			}
			defer m.bgCancel()
			for i := 0; i < n; i++ {
				id := fmt.Sprint(i)
				m.tasks[id] = &Task{ID: id, Name: "fixture-" + id + ".mp4", SaveDir: dir, Status: StatusPaused, Provider: "fixture", Source: json.RawMessage(`{"id":"fixture"}`)}
				m.order = append(m.order, id)
			}
			data := m.marshalLocked()
			if err := fsutil.WriteFileAtomic(m.tasksPath(), data); err != nil {
				b.Fatal(err)
			}
			b.Run("Startup", func(b *testing.B) {
				for b.Loop() {
					q, err := New(opts)
					if err != nil || len(q.order) != n {
						b.Fatal("reload", err)
					}
					q.bgCancel()
				}
			})
			if n == 0 {
				return
			}
			b.Run("List", func(b *testing.B) {
				for b.Loop() {
					if len(m.List()) != n {
						b.Fatal("count")
					}
				}
			})
			b.Run("ListJSON", func(b *testing.B) {
				for b.Loop() {
					if _, err := json.Marshal(m.List()); err != nil {
						b.Fatal(err)
					}
				}
			})
			b.Run("MarshalLocked", func(b *testing.B) {
				for b.Loop() {
					m.mu.Lock()
					out := m.marshalLocked()
					m.mu.Unlock()
					if len(out) != len(data) {
						b.Fatal("size")
					}
				}
			})
			b.Run("AtomicIO", func(b *testing.B) {
				b.SetBytes(int64(len(data)))
				for b.Loop() {
					if err := fsutil.WriteFileAtomic(m.tasksPath(), data); err != nil {
						b.Fatal(err)
					}
				}
			})
			b.Run("WriteLatest", func(b *testing.B) {
				for b.Loop() {
					m.dirty = true
					if err := m.writeLatest(); err != nil {
						b.Fatal(err)
					}
				}
			})
		})
	}
}
