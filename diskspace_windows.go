//go:build windows

package main

// diskSpace reports nothing on Windows.
//
// ponytail: the standard library has no call for it there; golang.org/x/sys
// has GetDiskFreeSpaceEx if a Windows server ever wants the gauge.
func diskSpace(string) (total, free float64, ok bool) { return 0, 0, false }
