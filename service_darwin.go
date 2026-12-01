//go:build darwin

package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// A system service's places (Rulings 3 and 4): one directory holds the
// library, its config file and the binary the daemon runs, as root.
const systemLibrary = "/Library/Application Support/summareader-sync"

func systemDataDir() string { return systemLibrary }
func systemBinary() string  { return filepath.Join(systemLibrary, "bin", "summareader-sync") }

// The library is made 0700, which is all the protection it needs here.
func protectDirectory(string) error { return nil }

func isAdmin() bool { return os.Geteuid() == 0 }

// plistPath is the user's agent or the machine's daemon.
func plistPath(system bool) (string, error) {
	if system {
		return filepath.Join("/Library/LaunchDaemons", serviceLabel+".plist"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, "Library", "LaunchAgents", serviceLabel+".plist"), nil
}

func launchdDomain(system bool) string {
	if system {
		return "system"
	}
	return fmt.Sprintf("gui/%d", os.Getuid())
}

// Booted out first, because bootstrap refuses a label that is already loaded:
// that is what makes installing again an update, and a restart.
func installService(system bool, exe, config, _ string) error {
	path, err := plistPath(system)
	if err != nil {
		return err
	}
	_ = stopService(system)
	if system {
		if err := copyBinary(exe, systemBinary()); err != nil {
			return err
		}
		exe = systemBinary()
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(path, []byte(renderPlist(serviceLabel, exe, config, !system)), 0o644); err != nil {
		return err
	}
	// bootout returns before launchd has let go of the label, and a
	// bootstrap straight after it fails with "Bootstrap failed: 5".
	for try := 0; ; try++ {
		err := startService(system)
		if err == nil || try == 9 {
			return err
		}
		time.Sleep(300 * time.Millisecond)
	}
}

func uninstallService(system bool) error {
	path, err := plistPath(system)
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	// Not loaded is nothing to stop the removal for.
	_ = stopService(system)
	if err := os.Remove(path); err != nil {
		return err
	}
	if system {
		// The binary was only ever the daemon's; the library beside it stays.
		return os.RemoveAll(filepath.Dir(systemBinary()))
	}
	return nil
}

// KeepAlive brings a killed job straight back, so stopping is unloading and
// starting is loading it again.
func startService(system bool) error {
	path, err := plistPath(system)
	if err != nil {
		return err
	}
	_, err = runTool("launchctl", "bootstrap", launchdDomain(system), path)
	return err
}

func stopService(system bool) error {
	_, err := runTool("launchctl", "bootout", launchdDomain(system)+"/"+serviceLabel)
	return err
}

func serviceStatusOf(system bool) (serviceStatus, error) {
	path, err := plistPath(system)
	if err != nil {
		return serviceStatus{}, err
	}
	text, err := os.ReadFile(path)
	if err != nil {
		return serviceStatus{}, nil
	}
	values, err := plistValues(string(text))
	if err != nil {
		return serviceStatus{}, fmt.Errorf("%s: %w", path, err)
	}
	args, _ := values["ProgramArguments"].([]string)
	exe, config := serviceTarget(args)
	out, err := runTool("launchctl", "print", launchdDomain(system)+"/"+serviceLabel)
	running := err == nil && strings.Contains(out, "state = running")
	return serviceStatus{Installed: true, Running: running, Config: config, Exe: exe}, nil
}
