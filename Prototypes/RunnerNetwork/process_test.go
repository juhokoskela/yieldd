package main

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"testing"
	"time"
)

func noErr(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func req(t *testing.T, cond bool, args ...any) {
	t.Helper()
	if !cond {
		t.Fatal(args...)
	}
}

func socketTestDirectory(t *testing.T) string {
	t.Helper()
	parent := os.TempDir()
	if len(filepath.Join(parent, "yn-1234567890", "relay.sock.vm")) >= 104 {
		parent = "/tmp"
	}
	dir, err := os.MkdirTemp(parent, "yn-")
	if err != nil {
		t.Fatalf("create socket directory (set TMPDIR to a short writable path): %v", err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	req(t, len(filepath.Join(dir, "relay.sock.vm")) < 104, "socket path exceeds Darwin's limit; set TMPDIR to a shorter path")
	return dir
}

func runInRelayProcess(t *testing.T) bool {
	t.Helper()
	const marker = "YIELDD_RELAY_TEST"
	if os.Getenv(marker) == t.Name() {
		return false
	}
	exe, err := os.Executable()
	noErr(t, err)
	ctx, cancel := context.WithTimeout(t.Context(), 35*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, exe, "-test.run=^"+regexp.QuoteMeta(t.Name())+"$", "-test.timeout=30s")
	cmd.Env = append(os.Environ(), marker+"="+t.Name())
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("relay test process: %v\n%s", err, out)
	}
	return true
}
