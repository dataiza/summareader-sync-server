//go:build windows

package main

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"unicode/utf16"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// The user's Run key rather than a logon task: making a task that starts at
// logon wants administrator rights, and a service of one user must not.
const runKeyPath = `Software\Microsoft\Windows\CurrentVersion\Run`

// installedRunCommand is the Run key's value, and whether there is one.
func installedRunCommand() (string, bool) {
	key, err := registry.OpenKey(registry.CURRENT_USER, runKeyPath, registry.QUERY_VALUE)
	if err != nil {
		return "", false
	}
	defer key.Close()
	command, _, err := key.GetStringValue(serviceRunName)
	return command, err == nil
}

// Stopped and started again, so that installing again is an update. Stopped
// first, while the Run key still names the server that is running.
func installUserService(exe, config, _ string) error {
	if err := stopUserService(); err != nil {
		return err
	}
	key, _, err := registry.CreateKey(registry.CURRENT_USER, runKeyPath, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	if err := key.SetStringValue(serviceRunName, runKeyCommand(exe, config)); err != nil {
		return err
	}
	return startUserService()
}

func uninstallUserService() error {
	if _, ok := installedRunCommand(); !ok {
		return nil
	}
	if err := stopUserService(); err != nil {
		return err
	}
	key, err := registry.OpenKey(registry.CURRENT_USER, runKeyPath, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	return key.DeleteValue(serviceRunName)
}

// startUserService runs the Run key's own command line, detached, as a logon
// would. Already running is done.
func startUserService() error {
	command, ok := installedRunCommand()
	if !ok {
		return errors.New("not installed: run `service install --user` first")
	}
	pids, err := serverPIDs()
	if err != nil || len(pids) > 0 {
		return err
	}
	cmd := exec.Command("conhost.exe")
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CmdLine:       command,
		CreationFlags: windows.DETACHED_PROCESS | windows.CREATE_NEW_PROCESS_GROUP,
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	return cmd.Process.Release()
}

// stopUserService ends the server the Run key started and no other. conhost
// goes with it, having nothing left to host.
func stopUserService() error {
	pids, err := serverPIDs()
	if err != nil {
		return err
	}
	for _, pid := range pids {
		p, err := windows.OpenProcess(windows.PROCESS_TERMINATE, false, pid)
		if err != nil {
			return err
		}
		err = windows.TerminateProcess(p, 0)
		windows.CloseHandle(p)
		if err != nil {
			return err
		}
	}
	return nil
}

// serverPIDs is every process running the installed exe with its config.
// Asked of PowerShell, the one thing on every Windows that reads another
// process's command line; encoded, so no path is ever re-quoted on the way.
func serverPIDs() ([]uint32, error) {
	command, ok := installedRunCommand()
	if !ok {
		return nil, nil
	}
	exe, config := serviceTarget(splitCommandLine(command))
	script := utf16.Encode([]rune(serverProcessScript(exe, config)))
	raw := make([]byte, 2*len(script))
	for i, u := range script {
		binary.LittleEndian.PutUint16(raw[2*i:], u)
	}
	out, err := runTool("powershell.exe", "-NoProfile", "-NonInteractive",
		"-EncodedCommand", base64.StdEncoding.EncodeToString(raw))
	if err != nil {
		return nil, err
	}
	var pids []uint32
	for _, field := range strings.Fields(out) {
		if n, err := strconv.ParseUint(field, 10, 32); err == nil {
			pids = append(pids, uint32(n))
		}
	}
	return pids, nil
}

func userServiceStatus() (serviceStatus, error) {
	command, ok := installedRunCommand()
	if !ok {
		return serviceStatus{}, nil
	}
	exe, config := serviceTarget(splitCommandLine(command))
	pids, err := serverPIDs()
	if err != nil {
		return serviceStatus{}, err
	}
	return serviceStatus{Installed: true, Running: len(pids) > 0, Config: config, Exe: exe}, nil
}
