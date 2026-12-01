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

func userPlistPath() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, "Library", "LaunchAgents", serviceLabel+".plist"), nil
}

func guiDomain() string { return fmt.Sprintf("gui/%d", os.Getuid()) }

// Booted out first, because bootstrap refuses a label that is already loaded:
// that is what makes installing again an update, and a restart.
func installUserService(exe, config, _ string) error {
	path, err := userPlistPath()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(path, []byte(renderPlist(serviceLabel, exe, config, true)), 0o644); err != nil {
		return err
	}
	_ = stopUserService()
	// bootout returns before launchd has let go of the label, and a
	// bootstrap straight after it fails with "Bootstrap failed: 5".
	for try := 0; ; try++ {
		err := startUserService()
		if err == nil || try == 9 {
			return err
		}
		time.Sleep(300 * time.Millisecond)
	}
}

func uninstallUserService() error {
	path, err := userPlistPath()
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	// Not loaded is nothing to stop the removal for.
	_ = stopUserService()
	return os.Remove(path)
}

// KeepAlive brings a killed job straight back, so stopping is unloading and
// starting is loading it again.
func startUserService() error {
	path, err := userPlistPath()
	if err != nil {
		return err
	}
	_, err = runTool("launchctl", "bootstrap", guiDomain(), path)
	return err
}

func stopUserService() error {
	_, err := runTool("launchctl", "bootout", guiDomain()+"/"+serviceLabel)
	return err
}

func userServiceStatus() (serviceStatus, error) {
	path, err := userPlistPath()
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
	out, err := runTool("launchctl", "print", guiDomain()+"/"+serviceLabel)
	running := err == nil && strings.Contains(out, "state = running")
	return serviceStatus{Installed: true, Running: running, Config: config, Exe: exe}, nil
}
