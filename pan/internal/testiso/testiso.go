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
	{"Library", "Application Support", "VideoDownloader"},
	{"Library", "Application Support", "LinkDownloader"},
	{"Library", "Application Support", "PanDL"},
	{"Library", "Preferences"},
	{"Library", "Containers"},
	{"Library", "Group Containers"},
	{"AppData", "Roaming", "VideoDownloader"},
	{"AppData", "Roaming", "LinkDownloader"},
	{"AppData", "Roaming", "PanDL"},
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

func captureRealHomes() []string {
	var homes []string
	add := func(raw string) {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			return
		}
		resolved := resolvePath(raw)
		if resolved == "" {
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

	isoRoot := strings.TrimSpace(os.Getenv(isolationRootEnv))
	var isoResolved string
	if isoRoot != "" {
		isoResolved = resolvePath(isoRoot)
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
		rc := resolvePath(c)
		if isoResolved != "" && isSameOrChild(rc, isoResolved) {
			continue
		}
		add(rc)
	}
	return homes
}

// RealHomeDirs returns the canonical real host user home directory path(s)
// captured before RunMain redirects environment variables.
func RealHomeDirs() []string {
	out := make([]string, len(realHomes))
	copy(out, realHomes)
	return out
}

func resolvePath(p string) string {
	abs, err := filepath.Abs(p)
	if err != nil {
		abs = filepath.Clean(p)
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		return filepath.Clean(resolved)
	}
	// filepath.EvalSymlinks fails on dangling symlinks (when the target does not
	// exist yet on disk). Resolve component-by-component via os.Lstat/os.Readlink
	// so dangling symlinks targeting forbidden real user paths are still caught.
	return resolveWithDanglingSymlinks(abs, 0)
}

func resolveWithDanglingSymlinks(abs string, depth int) string {
	const maxLinks = 40
	abs = filepath.Clean(abs)
	if depth >= maxLinks {
		return abs
	}

	vol := filepath.VolumeName(abs)
	rest := strings.TrimPrefix(abs, vol)
	sep := string(filepath.Separator)
	leadingSep := strings.HasPrefix(rest, sep)
	parts := strings.Split(strings.TrimPrefix(rest, sep), sep)

	cur := vol
	if leadingSep {
		cur += sep
	}

	for i, part := range parts {
		if part == "" || part == "." {
			continue
		}
		if cur == "" {
			cur = part
		} else {
			cur = filepath.Join(cur, part)
		}
		info, err := os.Lstat(cur)
		if err != nil {
			if i+1 < len(parts) {
				cur = filepath.Join(append([]string{cur}, parts[i+1:]...)...)
			}
			return filepath.Clean(cur)
		}
		if info.Mode()&os.ModeSymlink != 0 {
			target, err := os.Readlink(cur)
			if err != nil {
				if i+1 < len(parts) {
					cur = filepath.Join(append([]string{cur}, parts[i+1:]...)...)
				}
				return filepath.Clean(cur)
			}
			if !filepath.IsAbs(target) {
				target = filepath.Join(filepath.Dir(cur), target)
			}
			if i+1 < len(parts) {
				target = filepath.Join(append([]string{target}, parts[i+1:]...)...)
			}
			return resolveWithDanglingSymlinks(target, depth+1)
		}
	}
	return filepath.Clean(cur)
}

func normCase(p string) string {
	p = filepath.Clean(p)
	if runtime.GOOS == "windows" {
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
	resolved := resolvePath(path)

	homes := append([]string(nil), realHomes...)
	for _, h := range extraRealHomes {
		if strings.TrimSpace(h) != "" {
			homes = append(homes, resolvePath(h))
		}
	}

	for _, home := range homes {
		for _, parts := range forbiddenSubtrees {
			forbidden := resolvePath(filepath.Join(append([]string{home}, parts...)...))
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
				forbidden = resolvePath(filepath.Join(append([]string{home}, parts...)...))
			}
			if samePath(resolved, forbidden) {
				return fmt.Errorf(
					"test isolation violation: %s resolved to real user root %q (matches forbidden %q)",
					label, resolved, forbidden,
				)
			}
		}
	}
	return nil
}

// AssertRuntimeIsolated checks process env vars and Go stdlib user dir lookups
// (UserHomeDir, UserConfigDir, UserCacheDir) to verify no real user data path
// is active during tests.
func AssertRuntimeIsolated(extraRealHomes ...string) error {
	requiredVars := []string{"APPDATA"}
	if runtime.GOOS == "windows" {
		requiredVars = append(requiredVars, "USERPROFILE")
	} else {
		requiredVars = append(requiredVars, "HOME")
	}
	for _, k := range requiredVars {
		if err := AssertIsolatedPath(os.Getenv(k), "env "+k, extraRealHomes...); err != nil {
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
			if err := AssertIsolatedPath(v, "env "+k, extraRealHomes...); err != nil {
				return err
			}
		}
	}

	if d, err := os.UserHomeDir(); err == nil {
		if err := AssertIsolatedPath(d, "os.UserHomeDir()", extraRealHomes...); err != nil {
			return err
		}
	}
	if d, err := os.UserConfigDir(); err == nil {
		if err := AssertIsolatedPath(d, "os.UserConfigDir()", extraRealHomes...); err != nil {
			return err
		}
	}
	if d, err := os.UserCacheDir(); err == nil {
		if err := AssertIsolatedPath(d, "os.UserCacheDir()", extraRealHomes...); err != nil {
			return err
		}
	}
	return nil
}

// RunMain isolates user/config/cache/data env vars into a fresh temporary
// directory, verifies isolation before and after running tests, cleans up the
// temp directory, and returns the exit code for os.Exit.
func RunMain(m *testing.M) int {
	root, err := os.MkdirTemp("", "pandl-test-iso-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "testiso: failed to create temp root: %v\n", err)
		return 2
	}
	defer os.RemoveAll(root)

	root = resolvePath(root)
	if err := AssertIsolatedPath(root, "test isolation root"); err != nil {
		fmt.Fprintf(os.Stderr, "testiso: %v\n", err)
		return 2
	}

	homeDir := filepath.Join(root, "home")
	subdirs := map[string]string{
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
		_ = os.Setenv(k, dir)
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
