//go:build windows

package main

import "syscall"

// cpuSeconds is the CPU time this process has used, user and system together,
// for process_cpu_seconds_total.
func cpuSeconds() (float64, bool) {
	handle, err := syscall.GetCurrentProcess()
	if err != nil {
		return 0, false
	}
	var created, exited, kernel, user syscall.Filetime
	if err := syscall.GetProcessTimes(handle, &created, &exited, &kernel, &user); err != nil {
		return 0, false
	}
	// A Filetime counts 100-nanosecond intervals.
	ticks := func(t syscall.Filetime) float64 {
		return float64(uint64(t.HighDateTime)<<32 | uint64(t.LowDateTime))
	}
	return (ticks(kernel) + ticks(user)) / 1e7, true
}
