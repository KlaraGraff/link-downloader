package queue

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"pandl/internal/config"
	"pandl/internal/engine"
)

func reviewOptions(t *testing.T) Options {
	d := t.TempDir()
	return Options{DataDir: d, Defaults: config.Defaults(filepath.Join(d, "downloads"))}
}

func reviewManager(t *testing.T, opts Options) *Manager {
	m, e := New(opts)
	if e != nil {
		t.Fatal(e)
	}
	return m
}

func TestReviewSystemPauseRelaunch(t *testing.T) {
	opts := reviewOptions(t)
	m := reviewManager(t, opts)
	m.tasks["manual"] = &Task{ID: "manual", Status: StatusQueued}
	m.tasks["active"] = &Task{ID: "active", Status: StatusQueued}
	m.order = []string{"manual", "active"}
	m.Pause("manual")
	if ids := m.PauseForSystem(); len(ids) != 1 || ids[0] != "active" {
		t.Fatal(ids)
	}
	m.Close()
	next := reviewManager(t, opts)
	defer next.Close()
	next.ResumeSystemPaused()
	if status(next, "manual") != StatusPaused || status(next, "active") != StatusQueued {
		t.Fatalf("after relaunch + resume: manual=%s active=%s", status(next, "manual"), status(next, "active"))
	}
}

type reviewResolver struct{ entered, gate chan struct{} }

func (r reviewResolver) Resolve(ctx context.Context, _ json.RawMessage, _ bool) (*engine.Source, error) {
	close(r.entered)
	<-ctx.Done()
	<-r.gate
	return nil, ctx.Err()
}

func reviewRunning(t *testing.T, o Options) (*Manager, string, chan struct{}) {
	m := reviewManager(t, o)
	r := reviewResolver{make(chan struct{}), make(chan struct{})}
	m.Register("review", r)
	m.Start()
	v, e := m.Add(AddRequest{Provider: "review", Name: "test", Source: json.RawMessage("{}")})
	if e != nil {
		t.Fatal(e)
	}
	<-r.entered
	return m, v.ID, r.gate
}

func TestReviewManualPauseSnapshot(t *testing.T) {
	opts := reviewOptions(t)
	m, id, gate := reviewRunning(t, opts)
	defer m.Close()
	defer close(gate)
	m.PauseForSystem()
	m.Pause(id)
	if e := m.flush(); e != nil {
		t.Fatal(e)
	}
	d := reviewOptions(t)
	b, e := os.ReadFile(m.tasksPath())
	if e != nil {
		t.Fatal(e)
	}
	if e = os.WriteFile(filepath.Join(d.DataDir, "tasks.json"), b, 0600); e != nil {
		t.Fatal(e)
	}
	next := reviewManager(t, d)
	defer next.Close()
	next.ResumeSystemPaused()
	if status(next, id) != StatusPaused {
		t.Fatalf("user pause persisted as %s, reloaded as %s", status(m, id), status(next, id))
	}
}

func TestReviewRemoveDuringPause(t *testing.T) {
	m, id, gate := reviewRunning(t, reviewOptions(t))
	defer m.Close()
	m.PauseForSystem()
	m.ResumeSystemPaused()
	done := make(chan error, 1)
	go func() { done <- m.RemoveMany(context.Background(), []string{id}, false) }()
	waitFor(t, "removal started", func() bool { m.mu.Lock(); defer m.mu.Unlock(); return m.jobs[id].phase == "正在删除" })
	close(gate)
	e := <-done
	if e != nil || status(m, id) != "" {
		t.Fatalf("removeMany error=%v, task left as %s", e, status(m, id))
	}
}

func TestReviewRetryDuringHold(t *testing.T) {
	m := reviewManager(t, reviewOptions(t))
	defer m.Close()
	var fire func()
	m.afterFunc = func(_ time.Duration, f func()) *time.Timer { fire = f; return time.AfterFunc(time.Hour, func() {}) }
	active := &Task{ID: "active", Status: StatusQueued}
	failed := &Task{ID: "failed", Status: StatusRunning}
	m.order = []string{"active", "failed"}
	m.tasks[active.ID] = active
	m.tasks[failed.ID] = failed
	m.finishJob(context.Background(), failed, &job{}, errors.New("transient error"))
	if failed.Status != StatusFailed || fire == nil {
		t.Fatal("no retry")
	}
	m.PauseForSystem()
	if active.Status != StatusPaused {
		t.Fatal("hold missing")
	}
	fire()
	m.ResumeSystemPaused()
	if failed.Status != StatusFailed || failed.RetryAt != 0 || failed.Error == "" || failed.AutoRetries != 1 {
		t.Fatalf("retry during hold: active=%s failed=%s", active.Status, failed.Status)
	}
}
