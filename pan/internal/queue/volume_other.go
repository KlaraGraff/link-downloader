//go:build !darwin

package queue

var idsDrift = func(string) bool { return false }
