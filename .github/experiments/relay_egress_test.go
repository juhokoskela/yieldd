package main

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/transport"
)

const egressDestination = "192.0.2.1:443"

func TestSeparateEgressTransfer(t *testing.T) {
	origin, err := net.Listen("tcp4", "127.0.0.1:0")
	noErr(t, err)
	defer origin.Close()
	dir := socketTestDirectory(t)
	path := filepath.Join(dir, "relay.sock")
	ctx, cancel := context.WithTimeout(context.Background(), 65*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, os.Getenv("RELAY_TEST_BINARY"), "-test.run=^TestOutboundRelayProcess$")
	cmd.Env = append(os.Environ(), "EGRESS_SOCKET="+path, "EGRESS_ORIGIN="+origin.Addr().String())
	cmd.Stderr = os.Stderr
	control, err := cmd.StdinPipe()
	noErr(t, err)
	stdout, err := cmd.StdoutPipe()
	noErr(t, err)
	noErr(t, cmd.Start())
	t.Cleanup(func() {
		_ = control.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("relay exit: %v", err)
		}
	})
	fromRelay := bufio.NewReader(stdout)
	reply := func() string {
		line, err := fromRelay.ReadString('\n')
		noErr(t, err)
		return strings.TrimSpace(line)
	}
	req(t, reply() == "READY", "relay failed to start")
	guest := attachBulkGuest(t, dir, path)
	conn, err := guestDial(t.Context(), guest, egressDestination)
	noErr(t, err)
	defer conn.Close()
	measureExchange(t, origin, conn, 8, func() {
		_, err := io.WriteString(control, "start\n")
		noErr(t, err)
		req(t, reply() == "STARTED", "relay failed to start counters")
	}, func() {
		_, err := io.WriteString(control, "end\n")
		noErr(t, err)
		sample := reply()
		req(t, strings.HasPrefix(sample, "RELAY_COST "), sample)
		t.Log(sample)
	})
}

// This process runs the relay side of the existing outbound TCP test. The one
// benchmark destination connects to the private echo server in the guest driver.
func TestOutboundRelayProcess(t *testing.T) {
	path := os.Getenv("EGRESS_SOCKET")
	if path == "" {
		t.Skip("started by the separate egress driver")
	}
	host, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: path, Net: "unixgram"})
	noErr(t, err)
	defer host.Close()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	dial := func(network, address string) (net.Conn, error) {
		if network != "tcp" || address != egressDestination {
			return nil, fmt.Errorf("unexpected benchmark destination %s %s", network, address)
		}
		return net.Dial("tcp4", os.Getenv("EGRESS_ORIGIN"))
	}
	counts := new(denialCounters)
	network, err := newRelayNetwork(dial, newRelayDNS(ctx, func(_ context.Context, network, address string) (net.Conn, error) {
		return dial(network, address)
	}, counts))
	noErr(t, err)
	done := make(chan error, 1)
	go func() {
		peer, err := transport.AcceptVfkit(host)
		if err == nil {
			err = network.AcceptVfkit(ctx, filteredConn{peer, counts})
		}
		done <- err
	}()
	fmt.Println("READY")
	input := bufio.NewScanner(os.Stdin)
	req(t, input.Scan() && input.Text() == "start", "missing measurement start")
	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	startCPU := processCPU(t)
	fmt.Println("STARTED")
	req(t, input.Scan() && input.Text() == "end", "missing measurement end")
	elapsedCPU := processCPU(t) - startCPU
	runtime.ReadMemStats(&after)
	fmt.Printf("RELAY_COST %d %d %.6f\n", after.TotalAlloc-before.TotalAlloc, after.Mallocs-before.Mallocs, elapsedCPU.Seconds())
	_, err = io.Copy(io.Discard, os.Stdin)
	noErr(t, err)
	cancel()
	host.Close()
	<-done
}

func processCPU(t *testing.T) time.Duration {
	t.Helper()
	var usage syscall.Rusage
	noErr(t, syscall.Getrusage(syscall.RUSAGE_SELF, &usage))
	return time.Duration(usage.Utime.Nano() + usage.Stime.Nano())
}
