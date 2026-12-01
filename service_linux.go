//go:build linux

package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
)

// userUnitPath honours XDG_CONFIG_HOME, because systemd looks nowhere else.
func userUnitPath() (string, error) {
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "systemd", "user", serviceUnit), nil
}

func systemctl(args ...string) error {
	_, err := runTool("systemctl", append([]string{"--user"}, args...)...)
	return err
}

// installUserService restarts rather than `enable --now`, which leaves a
// running server on the unit it was started from: installing again is how a
// changed address or binary reaches it.
func installUserService(exe, config, dataDir string) error {
	path, err := userUnitPath()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(path, []byte(renderUserUnit(exe, config, dataDir)), 0o644); err != nil {
		return err
	}
	for _, args := range [][]string{{"daemon-reload"}, {"enable", serviceUnit}, {"restart", serviceUnit}} {
		if err := systemctl(args...); err != nil {
			return err
		}
	}
	return nil
}

func uninstallUserService() error {
	path, err := userUnitPath()
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	// Disabled before removing: the enable symlink outlives the unit file and
	// leaves systemd complaining about it at every login. A unit that was
	// never enabled is nothing to stop the removal for.
	_ = systemctl("disable", "--now", serviceUnit)
	if err := os.Remove(path); err != nil {
		return err
	}
	return systemctl("daemon-reload")
}

func startUserService() error { return systemctl("start", serviceUnit) }
func stopUserService() error  { return systemctl("stop", serviceUnit) }

// installedUserUnit is what the installed unit runs, and whether there is one.
func installedUserUnit() (exe, config string, ok bool) {
	path, err := userUnitPath()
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

func userServiceStatus() (serviceStatus, error) {
	exe, config, ok := installedUserUnit()
	if !ok {
		return serviceStatus{}, nil
	}
	running := systemctl("is-active", "--quiet", serviceUnit) == nil
	return serviceStatus{Installed: true, Running: running, Config: config, Exe: exe}, nil
}
