//go:build unix

package dam

import "syscall"

// processGone: no process has this pid any more (kill(pid, 0) says ESRCH).
func processGone(pid int) bool { return syscall.Kill(pid, 0) == syscall.ESRCH }
