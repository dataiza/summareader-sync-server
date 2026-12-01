//go:build linux

package main

import (
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
)

// A system service's places (Rulings 3 and 4): the library where a daemon's
// state goes, the binary where locally installed programs keep theirs, and an
// account of its own to run as, so a bug in the server is not root's.
const (
	systemUnitDir = "/etc/systemd/system"
	systemLibrary = "/var/lib/summareader-sync"
	systemUser    = "summareader-sync"
)

func systemDataDir() string { return systemLibrary }
func systemBinary() string  { return "/usr/local/lib/summareader-sync/summareader-sync" }

// The library is made 0700, which is all the protection it needs here.
func protectDirectory(string) error { return nil }

func isAdmin() bool { return os.Geteuid() == 0 }

// unitPath is where systemd looks for the unit. A user's honours
// XDG_CONFIG_HOME, because systemd looks nowhere else.
func unitPath(system bool) (string, error) {
	if system {
		return filepath.Join(systemUnitDir, serviceUnit), nil
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "systemd", "user", serviceUnit), nil
}

func systemctl(system bool, args ...string) error {
	if !system {
		args = append([]string{"--user"}, args...)
	}
	_, err := runTool("systemctl", args...)
	return err
}

// installService restarts rather than `enable --now`, which leaves a running
// server on the unit it was started from: installing again is how a changed
// address or binary reaches it.
func installService(system bool, exe, config, dataDir string) error {
	path, err := unitPath(system)
	if err != nil {
		return err
	}
	unit := renderUserUnit(exe, config, dataDir)
	if system {
		if err := prepareSystemAccount(exe, dataDir); err != nil {
			return err
		}
		unit = renderSystemUnit(systemBinary(), config, dataDir)
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(path, []byte(unit), 0o644); err != nil {
		return err
	}
	for _, args := range [][]string{{"daemon-reload"}, {"enable", serviceUnit}, {"restart", serviceUnit}} {
		if err := systemctl(system, args...); err != nil {
			return err
		}
	}
	return nil
}

// prepareSystemAccount makes the service's account when there is none, hands
// it the library, config file included, and puts the binary in its place.
func prepareSystemAccount(exe, dataDir string) error {
	if exec.Command("id", systemUser).Run() != nil {
		if _, err := runTool("useradd", "--system", "--home-dir", systemLibrary,
			"--shell", "/usr/sbin/nologin", systemUser); err != nil {
			return err
		}
	}
	// "user:" is the user and their login group, whatever useradd named it.
	if _, err := runTool("chown", "-R", systemUser+":", dataDir); err != nil {
		return err
	}
	return copyBinary(exe, systemBinary())
}

func uninstallService(system bool) error {
	path, err := unitPath(system)
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	// Disabled before removing: the enable symlink outlives the unit file and
	// leaves systemd complaining about it at every login. A unit that was
	// never enabled is nothing to stop the removal for.
	_ = systemctl(system, "disable", "--now", serviceUnit)
	if err := os.Remove(path); err != nil {
		return err
	}
	if system {
		// The binary was only ever the service's. The account stays: files
		// in the library it owns would otherwise belong to a bare number.
		if err := os.RemoveAll(filepath.Dir(systemBinary())); err != nil {
			return err
		}
	}
	return systemctl(system, "daemon-reload")
}

func startService(system bool) error { return systemctl(system, "start", serviceUnit) }
func stopService(system bool) error  { return systemctl(system, "stop", serviceUnit) }

// installedUnit is what the installed unit runs, and whether there is one.
func installedUnit(system bool) (exe, config string, ok bool) {
	path, err := unitPath(system)
	if err != nil {
		return "", "", false
	}
	text, err := os.ReadFile(path)
	if err != nil {
		return "", "", false
	}
	exe, config = serviceTarget(splitCommandLine(unitUnescape(execStart(string(text)))))
	return exe, config, true
}

func serviceStatusOf(system bool) (serviceStatus, error) {
	exe, config, ok := installedUnit(system)
	if !ok {
		return serviceStatus{}, nil
	}
	running := systemctl(system, "is-active", "--quiet", serviceUnit) == nil
	return serviceStatus{Installed: true, Running: running, Config: config, Exe: exe}, nil
}
