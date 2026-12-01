//go:build !linux && !darwin && !windows

package main

func installUserService(_, _, _ string) error   { return errServiceUnsupported }
func uninstallUserService() error               { return errServiceUnsupported }
func startUserService() error                   { return errServiceUnsupported }
func stopUserService() error                    { return errServiceUnsupported }
func userServiceStatus() (serviceStatus, error) { return serviceStatus{}, errServiceUnsupported }
