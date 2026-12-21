package testiso

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func TestMain(m *testing.M) {
	os.Exit(RunMain(m))
}

func TestRuntimeIsIsolatedUnderTempRoot(t *testing.T) {
	if err := AssertRuntimeIsolated(); err != nil {
		t.Fatalf("expected isolated runtime, got error: %v", err)
	}

	homes := RealHomeDirs()
	if len(homes) == 0 {
		t.Fatal("expected RealHomeDirs() to capture host user home")
	}

	isoRoot := os.Getenv(isolationRootEnv)
	if isoRoot == "" {
		t.Fatalf("expected %s to be set by RunMain", isolationRootEnv)
	}

	for _, fn := range []struct {
		name string
		get  func() (string, error)
	}{
		{"os.UserHomeDir", os.UserHomeDir},
		{"os.UserConfigDir", os.UserConfigDir},
		{"os.UserCacheDir", os.UserCacheDir},
	} {
		dir, err := fn.get()
		if err != nil {
			t.Fatalf("%s() failed: %v", fn.name, err)
		}
		if !isSameOrChild(dir, isoRoot) {
			t.Fatalf("%s() = %q is not inside isolation root %q", fn.name, dir, isoRoot)
		}
	}
}

func TestGuardFiresOnForbiddenRealUserPaths(t *testing.T) {
	realHome := t.TempDir()
	forbidden := []string{
		"",
		"   ",
		realHome,
		filepath.Join(realHome, "Library", "Application Support"),
		filepath.Join(realHome, "Library", "Application Support", "VideoDownloader"),
		filepath.Join(realHome, "Library", "Application Support", "VideoDownloader", "pan", "accounts.dat"),
		filepath.Join(realHome, "Library", "Application Support", "LinkDownloader"),
		filepath.Join(realHome, "Library", "Application Support", "PanDL"),
		filepath.Join(realHome, "Library", "Preferences"),
		filepath.Join(realHome, "Library", "Preferences", "io.github.linkdownloader.mac.plist"),
		filepath.Join(realHome, "Library", "Containers", "io.github.linkdownloader.mac", "Data"),
		filepath.Join(realHome, "Library", "Group Containers", "group.io.github.klaragraff.linkdownloader"),
		filepath.Join(realHome, "AppData", "Roaming"),
		filepath.Join(realHome, "AppData", "Local"),
		filepath.Join(realHome, "AppData", "Roaming", "VideoDownloader"),
		filepath.Join(realHome, "AppData", "Roaming", "PanDL"),
		filepath.Join(realHome, "VideoDownloader"),
		filepath.Join(realHome, "PanDL"),
		filepath.Join(realHome, ".config"),
		filepath.Join(realHome, ".config", "VideoDownloader"),
		filepath.Join(realHome, ".config", "LinkDownloader"),
		filepath.Join(realHome, ".config", "PanDL"),
		filepath.Join(realHome, "Downloads", "链接解析下载器"),
	}

	for _, bad := range forbidden {
		if err := AssertIsolatedPath(bad, "candidate", realHome); err == nil {
			t.Errorf("expected guard to fail on real user path %q, but it passed", bad)
		}
	}
}

func TestGuardFiresOnSymlinkEscapingToRealData(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink creation requires elevated privileges on Windows")
	}
	realHome := t.TempDir()
	targets := []string{
		filepath.Join(realHome, "Library", "Application Support", "VideoDownloader"),
		filepath.Join(realHome, ".config", "VideoDownloader"),
		filepath.Join(realHome, ".config", "PanDL", "nonexistent-sub"),
	}
	for i, target := range targets {
		link := filepath.Join(t.TempDir(), "escape")
		if err := os.Symlink(target, link); err != nil {
			t.Fatalf("case %d: symlink failed: %v", i, err)
		}
		if err := AssertIsolatedPath(link, "symlink"); err == nil {
			t.Fatalf("case %d: expected guard to fail on escaping symlink %q -> %q", i, link, target)
		}
		nested := filepath.Join(link, "pan", "accounts.dat")
		if err := AssertIsolatedPath(nested, "nested through symlink"); err == nil {
			t.Fatalf("case %d: expected guard to fail on nested path through escaping symlink %q", i, nested)
		}
	}
}

func TestGuardAllowsTempPathsWithAppNames(t *testing.T) {
	realHome := t.TempDir()
	td := t.TempDir()
	allowed := []string{
		filepath.Join(td, "VideoDownloader"),
		filepath.Join(td, "PanDL"),
		filepath.Join(td, "Library", "Application Support", "VideoDownloader"),
		filepath.Join(td, ".config", "PanDL"),
		filepath.Join(realHome, "AppData", "Local", "Temp", "pandl-test-123", "PanDL"),
	}
	for _, okPath := range allowed {
		if err := AssertIsolatedPath(okPath, "temp candidate", realHome); err != nil {
			t.Errorf("expected temp path %q to be allowed, got error: %v", okPath, err)
		}
	}
}

func TestRuntimeGuardFiresOnRealEnvVars(t *testing.T) {
	realHome := t.TempDir()

	t.Run("real APPDATA", func(t *testing.T) {
		t.Setenv("APPDATA", filepath.Join(realHome, "Library", "Application Support"))
		if err := AssertRuntimeIsolated(realHome); err == nil {
			t.Fatal("expected AssertRuntimeIsolated to fail on real APPDATA")
		}
	})

	t.Run("empty APPDATA", func(t *testing.T) {
		t.Setenv("APPDATA", "")
		if err := AssertRuntimeIsolated(realHome); err == nil {
			t.Fatal("expected AssertRuntimeIsolated to fail on empty APPDATA")
		}
	})

	t.Run("real HOME", func(t *testing.T) {
		t.Setenv("HOME", realHome)
		if err := AssertRuntimeIsolated(realHome); err == nil {
			t.Fatal("expected AssertRuntimeIsolated to fail on real HOME")
		}
	})

	t.Run("real PANDL_DATA_DIR", func(t *testing.T) {
		t.Setenv("PANDL_DATA_DIR", filepath.Join(realHome, "Library", "Application Support", "PanDL"))
		if err := AssertRuntimeIsolated(realHome); err == nil {
			t.Fatal("expected AssertRuntimeIsolated to fail on real PANDL_DATA_DIR")
		}
	})
}

func TestOwnedOutputs(t *testing.T) {
	root := t.TempDir()
	for _, bad := range []string{root, filepath.Join(root, "Library"), "../file", ".", "..", "nested/path", "a\\b", "a:b", "*"} {
		if _, err := PrivateDir(bad); err == nil {
			t.Errorf("accepted unsafe prefix %q", bad)
		}
	}
	for _, key := range []string{"VD_TORRENT_OUT", "VD_BTDIR", "MERGE_MP4_BENCH_DIR"} {
		var a, b string
		t.Run(key, func(t *testing.T) {
			t.Setenv(key, "example")
			t.Setenv("TMPDIR", root)
			t.Setenv("GOTMPDIR", root)
			a, b = OutputDir(t, key), OutputDir(t, key)
			base, err := SystemTemp()
			if err != nil || a == b || filepath.Dir(a) != base || filepath.Dir(b) != base {
				t.Fatal("outputs must be fresh siblings under system temp")
			}
		})
		for _, d := range []string{a, b} {
			if _, err := os.Lstat(d); !os.IsNotExist(err) {
				t.Error("output survived cleanup")
			}
		}
	}
}

func TestRuntimeRejectsUnownedSibling(t *testing.T) {
	sibling, err := PrivateDir("sibling")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(sibling)
	t.Setenv(isolationRootEnv, sibling)
	t.Setenv("PANDL_DATA_DIR", sibling)
	if AssertRuntimeIsolated() == nil {
		t.Fatal("trusted inherited root marker")
	}
}
