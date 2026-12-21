package queue

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"flag"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"pandl/internal/testiso"
)

// No inherited variable selects child mode. Only the launching test has
// both the fresh command-line nonce and the matching stdin payload.
var childToken = flag.String("queue-child-token", "", "internal queue test child")

type childRequest struct{ Token, Test, Dir, Mode string }

func launchChild(t *testing.T, cmd *exec.Cmd, name, dir, mode string) {
	t.Helper()
	token := rand.Text()
	marker := filepath.Join(dir, ".child-"+token)
	f, err := os.OpenFile(marker, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(childRequest{token, name, dir, mode})
	if err != nil {
		t.Fatal(err)
	}
	cmd.Args = append(cmd.Args, "-queue-child-token="+token)
	cmd.Stdin = bytes.NewReader(data)
}

func childMode(t *testing.T) childRequest {
	t.Helper()
	if *childToken == "" {
		return childRequest{}
	}
	var req childRequest
	if json.NewDecoder(os.Stdin).Decode(&req) != nil || req.Token != *childToken || req.Test != t.Name() ||
		!validChildDir(req.Dir, req.Token) {
		t.Fatal("invalid queue child request")
	}
	return req
}

func validChildDir(dir, token string) bool {
	if !filepath.IsLocal(token) || filepath.Base(token) != token || len(token) < 26 {
		return false
	}
	base, err := testiso.SystemTemp()
	if err != nil {
		return false
	}
	rel, err := filepath.Rel(base, dir)
	if err != nil || !filepath.IsLocal(rel) || !strings.HasPrefix(rel, "pandl-test-iso-") || len(strings.Split(rel, string(filepath.Separator))) < 3 {
		return false
	}
	if testiso.AssertIsolatedPath(dir, "queue child") != nil {
		return false
	}
	marker := filepath.Join(dir, ".child-"+token)
	info, err := os.Lstat(marker)
	return err == nil && info.Mode().IsRegular() && os.Remove(marker) == nil
}

func TestChildRequiresOneUseMarker(t *testing.T) {
	dir := t.TempDir()
	token := rand.Text()
	for _, key := range []string{"PANDL_TEST_START_CRASH", "PANDL_TEST_PERSIST_MODE", "PANDL_TEST_PERSIST_DIR", "PANDL_TEST_SINGLE_HARD_EXIT"} {
		t.Setenv(key, dir)
	}
	if childMode(t).Dir != "" || validChildDir(dir, token) {
		t.Fatal("accepted inherited settings or absent marker")
	}
	if err := os.WriteFile(filepath.Join(dir, ".child-"+token), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if validChildDir(dir, rand.Text()) || !validChildDir(dir, token) || validChildDir(dir, token) {
		t.Fatal("expected exactly one matching request")
	}
}
