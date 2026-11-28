//go:build !windows

package main

import "syscall"

// diskSpace is the size and the space still free on the filesystem holding
// dir, for summareader_server_disk_bytes. Free means available to this
// process, not the root reserve: that is the room the database can grow into.
func diskSpace(dir string) (total, free float64, ok bool) {
	var fs syscall.Statfs_t
	if err := syscall.Statfs(dir, &fs); err != nil {
		return 0, 0, false
	}
	block := float64(fs.Bsize)
	return float64(fs.Blocks) * block, float64(fs.Bavail) * block, true
}
