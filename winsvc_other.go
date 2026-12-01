//go:build !windows

package main

import "github.com/pocketbase/pocketbase"

func runningAsWindowsService() bool { return false }

// Never called: nothing but Windows starts a process as a Windows service.
func runWindowsService(*pocketbase.PocketBase) error { return errServiceUnsupported }
