// Package testiso provides central TestMain isolation and fail-fast real-path
// guards for all Go test suites in the pan engine and iOS PanBridge remuxer.
package testiso

import (
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const isolationRootEnv = "LD_GO_TEST_ISOLATION_ROOT"

var forbiddenSubtrees = [][]string{
	{"Library"},
	{"AppData", "Roaming"},
	{"LinkDownloader"},
	{"VideoDownloader"},
	{"PanDL"},
	{".config", "VideoDownloader"},
	{".config", "LinkDownloader"},
	{".config", "PanDL"},
	{"Downloads", "链接解析下载器"},
}

var forbiddenExactRoots = [][]string{
	nil,
	{"Library", "Application Support"},
	{"Library", "Caches"},
	{"AppData", "Roaming"},
	{"AppData", "Local"},
	{".config"},
	{".local", "share"},
	{".cache"},
}

var realHomes = captureRealHomes()
var runtimeRoot string // Set once by RunMain, never trusted from the environment.

func captureRealHomes() []string {
	var homes []string
	add := func(raw string) {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			return
		}
		resolved := filepath.Clean(raw)
		if !filepath.IsAbs(resolved) {
			return
		}
		for _, h := range homes {
			if samePath(h, resolved) {
				return
			}
		}
		homes = append(homes, resolved)
	}

	// Prefer OS account database (immune to HOME env overrides in subprocesses).
	if u, err := user.Current(); err == nil && u != nil && u.HomeDir != "" {
		add(u.HomeDir)
	}

	candidates := []string{
		os.Getenv("HOME"),
		os.Getenv("USERPROFILE"),
	}
	if hp := os.Getenv("HOMEPATH"); hp != "" {
		candidates = append(candidates, os.Getenv("HOMEDRIVE")+hp)
	}
	for _, c := range candidates {
		if strings.TrimSpace(c) == "" {
			continue
		}
		add(c)
	}
	return homes
}

// RealHomeDirs returns the absolute real host user home directory path(s)
// captured before RunMain redirects environment variables.
func RealHomeDirs() []string {
	out := make([]string, len(realHomes))
	copy(out, realHomes)
	return out
}

// Check each component before descending. Never follow a link, even one
// pointing back into the sandbox. Missing descendants are safe to create.
func checkComponents(path string) error {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return fmt.Errorf("expected a clean absolute path")
	}
	var parts []string
	for p := path; filepath.Dir(p) != p; p = filepath.Dir(p) {
		parts = append(parts, p)
	}
	for i := len(parts) - 1; i >= 0; i-- {
		info, err := os.Lstat(parts[i])
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("unsafe directory component")
		}
	}
	return nil
}

// SystemTemp ignores inherited TMPDIR/TEMP/TMP, including in child tests.
func SystemTemp() (string, error) {
	base := "/tmp"
	switch runtime.GOOS {
	case "darwin":
		base = "/private/tmp"
	case "windows":
		u, err := user.Current()
		if err != nil {
			return "", err
		}
		base = filepath.Join(u.HomeDir, "AppData", "Local", "Temp")
	}
	if err := AssertIsolatedPath(base, "system temp"); err != nil {
		return "", err
	}
	return base, nil
}

// PrivateDir always creates a new directory. An override supplies a
// name prefix only, never an existing directory to reuse.
func PrivateDir(leaf string) (string, error) {
	if leaf != "" && (!filepath.IsLocal(leaf) || filepath.Base(leaf) != leaf || leaf == "." || strings.ContainsAny(leaf, "/\\:*") || strings.IndexFunc(leaf, func(r rune) bool { return r < 32 }) >= 0) {
		return "", fmt.Errorf("expected a temporary directory name")
	}
	base, err := SystemTemp()
	if err != nil {
		return "", err
	}
	return os.MkdirTemp(base, "pandl-"+leaf+"-")
}

func OutputDir(t testing.TB, key string) string {
	t.Helper()
	leaf := os.Getenv(key)
	if leaf == "" {
		return t.TempDir()
	}
	dir, err := PrivateDir(leaf)
	if err != nil {
		t.Fatalf("%s: expected a temporary directory name", key)
	}
	t.Cleanup(func() {
		if err := os.RemoveAll(dir); err != nil {
			t.Error("temporary output cleanup failed")
		}
	})
	return dir
}

func normCase(p string) string {
	p = filepath.Clean(p)
	if runtime.GOOS == "windows" || runtime.GOOS == "darwin" {
		return strings.ToLower(p)
	}
	return p
}

func samePath(a, b string) bool {
	return normCase(a) == normCase(b)
}

func isSameOrChild(candidate, root string) bool {
	c := normCase(candidate)
	r := normCase(root)
	if c == r {
		return true
	}
	rel, err := filepath.Rel(r, c)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

// AssertIsolatedPath returns a non-nil error if path is empty or resolves to a
// forbidden real user data location under the host user's real home directory.
func AssertIsolatedPath(path, label string, extraRealHomes ...string) error {
	if strings.TrimSpace(path) == "" {
		return fmt.Errorf("test isolation violation: %s is empty or unset", label)
	}
	resolved := filepath.Clean(path)

	homes := append([]string(nil), realHomes...)
	for _, h := range extraRealHomes {
		if strings.TrimSpace(h) != "" {
			homes = append(homes, filepath.Clean(h))
		}
	}

	for _, home := range homes {
		for _, parts := range forbiddenSubtrees {
			forbidden := filepath.Join(append([]string{home}, parts...)...)
			if isSameOrChild(resolved, forbidden) {
				return fmt.Errorf(
					"test isolation violation: %s resolved to real user data path %q (inside forbidden %q)",
					label, resolved, forbidden,
				)
			}
		}
		for _, parts := range forbiddenExactRoots {
			forbidden := home
			if len(parts) > 0 {
				forbidden = filepath.Join(append([]string{home}, parts...)...)
			}
			if samePath(resolved, forbidden) {
				return fmt.Errorf(
					"test isolation violation: %s resolved to real user root %q (matches forbidden %q)",
					label, resolved, forbidden,
				)
			}
		}
	}
	return checkComponents(path)
}

// AssertRuntimeIsolated checks process env vars and Go stdlib user dir lookups
// (UserHomeDir, UserConfigDir, UserCacheDir) to verify no real user data path
// is active during tests.
func AssertRuntimeIsolated(extraRealHomes ...string) error {
	check := func(dir, label string) error {
		if runtimeRoot != "" && !isSameOrChild(dir, runtimeRoot) {
			return fmt.Errorf("test isolation violation: %s outside test root", label)
		}
		return AssertIsolatedPath(dir, label, extraRealHomes...)
	}
	requiredVars := []string{"APPDATA", "TMPDIR", "GOTMPDIR", "TEMP", "TMP"}
	if runtime.GOOS == "windows" {
		requiredVars = append(requiredVars, "USERPROFILE")
	} else {
		requiredVars = append(requiredVars, "HOME")
	}
	for _, k := range requiredVars {
		if err := check(os.Getenv(k), "env "+k); err != nil {
			return err
		}
	}

	optionalVars := []string{
		"HOME",
		"USERPROFILE",
		"LOCALAPPDATA",
		"XDG_CONFIG_HOME",
		"XDG_DATA_HOME",
		"XDG_CACHE_HOME",
		"PANDL_DATA_DIR",
		"PANDL_DOWNLOAD_DIR",
	}
	for _, k := range optionalVars {
		if v := os.Getenv(k); v != "" {
			if err := check(v, "env "+k); err != nil {
				return err
			}
		}
	}

	if d, err := os.UserHomeDir(); err == nil {
		if err := check(d, "os.UserHomeDir()"); err != nil {
			return err
		}
	}
	if d, err := os.UserConfigDir(); err == nil {
		if err := check(d, "os.UserConfigDir()"); err != nil {
			return err
		}
	}
	if d, err := os.UserCacheDir(); err == nil {
		if err := check(d, "os.UserCacheDir()"); err != nil {
			return err
		}
	}
	return nil
}

// RunMain isolates user/config/cache/data env vars into a fresh temporary
// directory, verifies isolation before and after running tests, cleans up the
// temp directory, and returns the exit code for os.Exit.
func RunMain(m *testing.M) int {
	root, err := PrivateDir("test-iso")
	if err != nil {
		fmt.Fprintf(os.Stderr, "testiso: failed to create temp root: %v\n", err)
		return 2
	}
	defer os.RemoveAll(root)
	runtimeRoot = root

	for _, key := range []string{"PANDL_TEST_START_CRASH", "PANDL_TEST_PERSIST_DIR", "PANDL_TEST_PERSIST_MODE", "PANDL_TEST_SINGLE_HARD_EXIT"} {
		os.Unsetenv(key)
	}
	if err := AssertIsolatedPath(root, "test isolation root"); err != nil {
		fmt.Fprintf(os.Stderr, "testiso: %v\n", err)
		return 2
	}

	homeDir := filepath.Join(root, "home")
	subdirs := map[string]string{
		"TMPDIR":             root,
		"GOTMPDIR":           root,
		"TEMP":               root,
		"TMP":                root,
		"HOME":               homeDir,
		"USERPROFILE":        homeDir,
		"APPDATA":            filepath.Join(root, "appdata"),
		"LOCALAPPDATA":       filepath.Join(root, "localappdata"),
		"XDG_CONFIG_HOME":    filepath.Join(root, "xdg_config"),
		"XDG_DATA_HOME":      filepath.Join(root, "xdg_data"),
		"XDG_CACHE_HOME":     filepath.Join(root, "xdg_cache"),
		"PANDL_DATA_DIR":     filepath.Join(root, "pan_data"),
		"PANDL_DOWNLOAD_DIR": filepath.Join(root, "pan_downloads"),
	}
	for k, dir := range subdirs {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "testiso: failed to create %s dir %q: %v\n", k, dir, err)
			return 2
		}
		if err := os.Setenv(k, dir); err != nil {
			return 2
		}
	}
	if vol := filepath.VolumeName(homeDir); vol != "" {
		_ = os.Setenv("HOMEDRIVE", vol)
		_ = os.Setenv("HOMEPATH", strings.TrimPrefix(homeDir, vol))
	}
	_ = os.Setenv(isolationRootEnv, root)

	if err := AssertRuntimeIsolated(); err != nil {
		fmt.Fprintf(os.Stderr, "testiso: pre-test isolation check failed: %v\n", err)
		return 2
	}

	code := m.Run()

	if err := AssertRuntimeIsolated(); err != nil {
		fmt.Fprintf(os.Stderr, "testiso: post-test isolation check failed: %v\n", err)
		return 2
	}
	return code
}
