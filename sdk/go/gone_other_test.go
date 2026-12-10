//go:build !unix

package dam

func processGone(int) bool { return true }
