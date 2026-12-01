//go:build linux

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The unit rendered, written where systemd looks, and read back by status —
// everything but systemctl itself, which this machine's user manager would
// otherwise be asked about.
func TestServiceLinuxUnitReadBack(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	path, err := unitPath(false)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(path, "/systemd/user/summareader-sync.service") {
		t.Errorf("path = %s", path)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(renderUserUnit("/opt/s", "/c/x.json", "/c")), 0o644); err != nil {
		t.Fatal(err)
	}
	exe, config, ok := installedUnit(false)
	if !ok || exe != "/opt/s" || config != "/c/x.json" {
		t.Errorf("read back %q %q %v", exe, config, ok)
	}
}
