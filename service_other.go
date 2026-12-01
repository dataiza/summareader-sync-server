//go:build !linux && !darwin && !windows

package main

// No place for a system service, which installSystem takes as unsupported.
func systemDataDir() string { return "" }
func systemBinary() string  { return "" }

// True, so that what is heard is that services are unsupported here.
func isAdmin() bool { return true }

func installService(_ bool, _, _, _ string) error { return errServiceUnsupported }
func uninstallService(bool) error                 { return errServiceUnsupported }
func startService(bool) error                     { return errServiceUnsupported }
func stopService(bool) error                      { return errServiceUnsupported }
func serviceStatusOf(bool) (serviceStatus, error) { return serviceStatus{}, errServiceUnsupported }
func protectDirectory(string) error               { return nil }
