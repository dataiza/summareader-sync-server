//go:build windows

package main

import (
	"encoding/csv"
	"strings"
)

func schtasks(args ...string) (string, error) { return runTool("schtasks", args...) }

// /Create /F replaces a task of the same name, and the running one is ended
// and run again so that installing again is an update.
func installUserService(exe, config, _ string) error {
	if _, err := schtasks(schtasksCreateArgs(exe, config)...); err != nil {
		return err
	}
	_ = stopUserService()
	return startUserService()
}

func uninstallUserService() error {
	if _, err := schtasks("/Query", "/TN", serviceTask); err != nil {
		return nil
	}
	_ = stopUserService()
	_, err := schtasks("/Delete", "/TN", serviceTask, "/F")
	return err
}

func startUserService() error { _, err := schtasks("/Run", "/TN", serviceTask); return err }
func stopUserService() error  { _, err := schtasks("/End", "/TN", serviceTask); return err }

// The verbose CSV row, without its header: HostName, TaskName, Next Run Time,
// Status, Logon Mode, Last Run Time, Last Result, Author, Task To Run, …
// Positions rather than header names, which Windows translates.
func userServiceStatus() (serviceStatus, error) {
	out, err := schtasks("/Query", "/TN", serviceTask, "/V", "/FO", "CSV", "/NH")
	if err != nil {
		return serviceStatus{}, nil
	}
	row, err := csv.NewReader(strings.NewReader(out)).Read()
	if err != nil || len(row) < 9 {
		return serviceStatus{Installed: true}, nil
	}
	exe, config := serviceTarget(splitCommandLine(row[8]))
	// ponytail: "Running" is the English status; a translated Windows reports
	// its own word, and this says not running. Ask the Task Scheduler COM API
	// if that turns out to matter.
	return serviceStatus{Installed: true, Running: row[3] == "Running", Config: config, Exe: exe}, nil
}
