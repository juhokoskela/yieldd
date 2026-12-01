package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func TestRelayOwnership(t *testing.T) {
	for _, tc := range []struct {
		action             string
		blockedDiagnostics bool
	}{
		{"eof", false}, {"input", false}, {"signal", false}, {"owner-killed", false},
		{"eof", true}, {"owner-killed", true},
	} {
		name := tc.action
		if tc.blockedDiagnostics {
			name += "-blocked-stderr"
		}
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(socketTestDirectory(t), "relay.sock")
			mode := "relay"
			if tc.action == "owner-killed" {
				mode = "owner"
			}
			cmd := ownershipCommand(mode, path)
			owner, err := cmd.StdinPipe()
			noErr(t, err)
			defer owner.Close()
			reader, writer, err := os.Pipe()
			noErr(t, err)
			defer reader.Close()
			defer writer.Close()
			cmd.Stdout, cmd.Stderr = writer, os.Stderr
			if tc.blockedDiagnostics {
				cmd.Stderr = fullDiagnosticPipe(t)
			}
			noErr(t, cmd.Start())
			done := make(chan struct{})
			var exitErr error
			go func() { exitErr = cmd.Wait(); close(done) }()
			t.Cleanup(func() {
				select {
				case <-done:
					return
				default:
					cmd.Process.Kill()
				}
				select {
				case <-done:
				case <-time.After(5 * time.Second):
					t.Error("ownership test process did not exit")
				}
			})
			noErr(t, reader.SetReadDeadline(time.Now().Add(5*time.Second)))
			dec := json.NewDecoder(reader)
			var pid int
			noErr(t, dec.Decode(&pid))
			req(t, pid > 0, "invalid relay PID", pid)
			relayExited := false
			t.Cleanup(func() {
				if !relayExited {
					syscall.Kill(pid, syscall.SIGKILL)
				}
			})
			var ready struct {
				Version int
				SSH     string
			}
			noErr(t, dec.Decode(&ready))
			req(t, ready.Version == 2, "unsupported readiness version", ready.Version)
			ssh, err := net.DialTimeout("unix", ready.SSH, time.Second)
			noErr(t, err)
			defer ssh.Close()
			switch tc.action {
			case "eof":
				err = owner.Close()
			case "input":
				_, err = owner.Write([]byte{1})
			case "signal":
				err = cmd.Process.Signal(syscall.SIGTERM)
			case "owner-killed":
				err = cmd.Process.Kill()
			}
			noErr(t, err)
			select {
			case <-done:
				req(t, exitErr == nil || tc.action == "owner-killed", "relay failed to stop cleanly", exitErr)
			case <-time.After(5 * time.Second):
				t.Fatal("relay or owner did not exit")
			}
			deadline := time.Now().Add(5 * time.Second)
			for !errors.Is(syscall.Kill(pid, 0), syscall.ESRCH) {
				req(t, !time.Now().After(deadline), "relay survived revocation")
				time.Sleep(10 * time.Millisecond)
			}
			relayExited = true
			_, err = os.Lstat(path)
			req(t, errors.Is(err, os.ErrNotExist), "relay retained socket", err)
			noErr(t, ssh.SetReadDeadline(time.Now().Add(time.Second)))
			_, err = ssh.Read(make([]byte, 1))
			netErr, isNet := err.(net.Error)
			req(t, err != nil && (!isNet || !netErr.Timeout()), "SSH connection remained open:", err)
		})
	}
}

func fullDiagnosticPipe(t *testing.T) *os.File {
	t.Helper()
	r, w, err := os.Pipe()
	noErr(t, err)
	t.Cleanup(func() { r.Close(); w.Close() })
	fd := int(w.Fd())
	noErr(t, unix.SetNonblock(fd, true))
	for _, chunk := range [][]byte{make([]byte, 4096), {0}} {
		for {
			if _, err := unix.Write(fd, chunk); errors.Is(err, unix.EAGAIN) {
				break
			} else {
				noErr(t, err)
			}
		}
	}
	noErr(t, unix.SetNonblock(fd, false))
	return w
}

func ownershipCommand(mode, path string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], "-test.run=^TestOwnedRelayProcess$", "-test.timeout=15s")
	cmd.Env = append(os.Environ(), "YIELDD_OWNER_MODE="+mode, "YIELDD_OWNER_SOCKET="+path)
	return cmd
}

func TestRelayStartupErrorWithBlockedStderr(t *testing.T) {
	cmd := ownershipCommand("invalid-socket", "relative.sock")
	owner, err := cmd.StdinPipe()
	noErr(t, err)
	defer owner.Close()
	cmd.Stderr = fullDiagnosticPipe(t)
	noErr(t, cmd.Start())
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		var exit *exec.ExitError
		req(t, errors.As(err, &exit) && exit.ExitCode() == 1, "expected startup failure, got", err)
	case <-time.After(5 * time.Second):
		cmd.Process.Kill()
		<-done
		t.Fatal("startup failure waited for stderr to drain")
	}
}

func TestOwnedRelayProcess(t *testing.T) {
	mode, path := os.Getenv("YIELDD_OWNER_MODE"), os.Getenv("YIELDD_OWNER_SOCKET")
	switch mode {
	case "invalid-socket":
		flag.CommandLine = flag.NewFlagSet("relay", flag.ExitOnError)
		os.Args = []string{"relay", "--socket", path}
		main()
	case "relay":
		ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM)
		defer cancel()
		noErr(t, json.NewEncoder(os.Stdout).Encode(os.Getpid()))
		noErr(t, runOwnedRelay(ctx, path, os.Stdin, os.Stdout, os.Stderr, relayIdentity{}, ""))
	case "owner":
		r, w, err := os.Pipe()
		noErr(t, err)
		defer r.Close()
		defer w.Close()
		child := ownershipCommand("relay", path)
		child.Stdin, child.Stdout, child.Stderr = r, os.Stdout, os.Stderr
		noErr(t, child.Start())
		r.Close()
		io.Copy(io.Discard, os.Stdin)
		w.Close()
		noErr(t, child.Wait())
	}
}
