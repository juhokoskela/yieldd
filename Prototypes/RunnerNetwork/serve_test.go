package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestServeRefusesSharedDirectoryAndPreservesExistingEndpoints(t *testing.T) {
	dir := t.TempDir()
	noErr(t, os.Chmod(dir, 0755))
	req(t, serve(t.Context(), filepath.Join(dir, "relay.sock"), io.Discard, new(denialCounters), "") != nil, "accepted shared dir")

	d1 := socketTestDirectory(t)
	p1 := filepath.Join(d1, "relay.sock")
	ln1, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: p1, Net: "unixgram"})
	noErr(t, err)
	defer ln1.Close()
	req(t, serve(t.Context(), p1, io.Discard, new(denialCounters), "") != nil, "replaced existing socket")
	_, err = os.Lstat(p1)
	noErr(t, err)

	if runInRelayProcess(t) {
		return
	}
	d2 := socketTestDirectory(t)
	p2 := filepath.Join(d2, "relay.sock")
	ln2, err := net.ListenUnix("unix", &net.UnixAddr{Name: p2 + ".ssh", Net: "unix"})
	noErr(t, err)
	defer ln2.Close()
	req(t, serve(t.Context(), p2, io.Discard, new(denialCounters), "") != nil, "replaced existing SSH endpoint")
	_, err = os.Lstat(p2 + ".ssh")
	noErr(t, err)
}

func TestServeCancellationBeforeGuestArrives(t *testing.T)    { testServeCancellation(t, false) }
func TestServeCancellationWithGuestAndSSHClient(t *testing.T) { testServeCancellation(t, true) }

func testServeCancellation(t *testing.T, connectGuest bool) {
	t.Helper()
	if runInRelayProcess(t) {
		return
	}
	path := filepath.Join(socketTestDirectory(t), "relay.sock")
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	reader, writer := net.Pipe()
	defer reader.Close()
	defer writer.Close()
	noErr(t, reader.SetReadDeadline(time.Now().Add(3*time.Second)))
	done := make(chan struct{})
	go func() { defer close(done); _ = serve(ctx, path, writer, new(denialCounters), "") }()
	t.Cleanup(func() {
		cancel()
		writer.Close()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Error("relay goroutine did not stop")
		}
	})
	var ready struct {
		Version int
		SSH     string
	}
	noErr(t, json.NewDecoder(reader).Decode(&ready))
	req(t, ready.Version == 2 && ready.SSH == path+".ssh", ready)
	info, err := os.Lstat(ready.SSH)
	req(t, err == nil && info.Mode()&os.ModeSocket != 0 && info.Mode().Perm() == 0600, info, err)
	var ssh net.Conn
	if connectGuest {
		guest, err := net.DialUnix("unixgram", &net.UnixAddr{Name: path + ".vm", Net: "unixgram"}, &net.UnixAddr{Name: path, Net: "unixgram"})
		noErr(t, err)
		defer guest.Close()
		_, err = guest.Write(sampleFrame())
		noErr(t, err)
		ssh, err = net.DialTimeout("unix", ready.SSH, time.Second)
		noErr(t, err)
		defer ssh.Close()
		noErr(t, ssh.SetReadDeadline(time.Now().Add(3*time.Second)))
	}
	cancel()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("relay did not stop")
	}
	if ssh != nil {
		_, err := ssh.Read(make([]byte, 1))
		netErr, isNet := err.(net.Error)
		req(t, err != nil && (!isNet || !netErr.Timeout()), "SSH client not closed:", err)
	}
	for _, p := range []string{path, ready.SSH} {
		_, err := os.Lstat(p)
		req(t, errors.Is(err, os.ErrNotExist), "socket retained:", p, err)
	}
}
