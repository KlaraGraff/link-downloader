package testiso_test

import (
	"errors"
	"io"
	"log"
	"net/http"
	"os"
	"regexp"
	"strings"
	"testing"
	"time"

	alog "github.com/anacrolix/log"

	"pandl/internal/config"
	"pandl/internal/provider/baidu"
	"pandl/internal/provider/direct"
	"pandl/internal/queue"
	"pandl/internal/share"
	"pandl/internal/testiso"
)

// Bind the original logger separately: assigning os.Stderr alone leaves
// log.Default writing to its old destination.
func captureDiagnostics(t *testing.T, exercise func()) {
	t.Helper()
	out, err := os.CreateTemp(t.TempDir(), "capture")
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	bound, err := os.CreateTemp(t.TempDir(), "bound-log")
	if err != nil {
		t.Fatal(err)
	}
	defer bound.Close()
	stdout, stderr, previous := os.Stdout, os.Stderr, log.Writer()
	handlers := alog.Default.Handlers
	defer func() { alog.Default.Handlers = handlers }()
	alog.Default.Handlers = []alog.Handler{alog.StreamHandler{W: bound, Fmt: alog.DefaultHandler.Fmt}}
	defer func() { os.Stdout, os.Stderr = stdout, stderr; log.SetOutput(previous) }()
	os.Stdout, os.Stderr = out, out
	log.SetOutput(bound)
	func() {
		defer testiso.DiagnosticLogs()()
		exercise()
	}()
	if info, err := bound.Stat(); err != nil || info.Size() != 0 || log.Writer() != bound {
		t.Fatal("logger bypassed redaction or was not restored")
	}
	b, err := os.ReadFile(out.Name())
	if err != nil {
		t.Fatal(err)
	}
	// Require the failure to actually log, and allow only size summaries.
	if !regexp.MustCompile(`^(diagnostic: redacted [1-9][0-9]* bytes\n)+$`).Match(b) {
		t.Fatal("missing diagnostic or unexpected unredacted output")
	}
}

type fakeTransport func(*http.Request) (*http.Response, error)

func (f fakeTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestNonJSONProviderLog(t *testing.T) {
	captureDiagnostics(t, func() {
		client := &http.Client{Transport: fakeTransport(func(r *http.Request) (*http.Response, error) {
			return &http.Response{
				Request: r, StatusCode: 200,
				Header: http.Header{"Content-Type": {"text/html; token=abc"}},
				Body:   io.NopCloser(strings.NewReader("<title>private</title>Cookie: sid=xyz\nAuthorization: Bearer short")),
			}, nil
		})}
		_, err := baidu.New(client, nil).Open(t.Context(), share.Link{ID: "1private"}, "")
		if err == nil || !strings.Contains(err.Error(), "private") {
			t.Fatal("expected non-JSON response with a private title")
		}
	})
}

func TestSignedQueueFailureLog(t *testing.T) {
	captureDiagnostics(t, func() {
		client := &http.Client{Transport: fakeTransport(func(r *http.Request) (*http.Response, error) {
			return nil, errors.New("Cookie: sid=xyz")
		})}
		dir := t.TempDir()
		settings := config.Defaults(dir)
		settings.MaxAutoRetries = 0
		m, err := queue.New(queue.Options{DataDir: dir, Defaults: settings})
		if err != nil {
			t.Fatal(err)
		}
		defer m.Close()
		m.Register(direct.ProviderID, direct.New(client))
		m.Start()
		raw, name, err := direct.Encode("https://fixture.invalid/private/file?signature=abc&token=qrs")
		if err != nil {
			t.Fatal(err)
		}
		task, err := m.Add(queue.AddRequest{Provider: direct.ProviderID, Source: raw, Name: name, Size: -1})
		if err != nil {
			t.Fatal(err)
		}
		for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); {
			view, err := m.Get(task.ID)
			if err != nil {
				t.Fatal(err)
			}
			if view.Status == queue.StatusFailed {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatal("expected queue failure")
	})
}

func TestTorrentDiagnosticLog(t *testing.T) {
	captureDiagnostics(t, func() { alog.Levelf(alog.Error, "tracker?token=abc") })
}
