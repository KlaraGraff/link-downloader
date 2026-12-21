package main

import (
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"

	"pandl/internal/testiso"
)

func TestMain(m *testing.M) { os.Exit(testiso.RunMain(m)) }

type vipFixture struct{ calls int }

func (f *vipFixture) RoundTrip(r *http.Request) (*http.Response, error) {
	f.calls++
	if f.calls == 1 {
		return nil, errors.New("Cookie: secret")
	}
	return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"secret":{"vip_level":2,"is_vip":"secret","error_msg":"secret","vip_cookie":"secret"}}`))}, nil
}

func TestDebugFixtureIsPrivate(t *testing.T) {
	transport := new(vipFixture)
	oldClient, oldArgs, oldIn, oldOut, oldErr := http.DefaultClient, os.Args, os.Stdin, os.Stdout, os.Stderr
	defer func() {
		http.DefaultClient, os.Args, os.Stdin, os.Stdout, os.Stderr = oldClient, oldArgs, oldIn, oldOut, oldErr
	}()
	http.DefaultClient = &http.Client{Transport: transport}
	os.Args = []string{"pandl-cli", "debug-baidu-vip"}
	in, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	_, err = io.WriteString(w, `{"accounts":[{"provider":"baidu","cookies":{"id":"secret"},"token":"secret"}]}`)
	w.Close()
	if err != nil {
		t.Fatal(err)
	}
	out, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	os.Stdin, os.Stdout, os.Stderr = in, out, out
	run()
	b, err := os.ReadFile(out.Name())
	if err != nil || transport.calls != 4 || strings.Contains(string(b), "secret") || !strings.Contains(string(b), "vip_level = 2") {
		t.Fatal("unexpected diagnostic output")
	}
	if _, err := os.Lstat(dataDir); !os.IsNotExist(err) {
		t.Error("fixture survived command")
	}
}
