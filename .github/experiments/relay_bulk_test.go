package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

func TestRelayBulkTransfer(t *testing.T) {
	origin, err := net.Listen("tcp4", "127.0.0.1:0")
	noErr(t, err)
	defer origin.Close()
	s, _ := testNetwork(t, func(string, string) (net.Conn, error) {
		return net.Dial("tcp4", origin.Addr().String())
	})
	conn, err := guestDial(t.Context(), s, "192.0.2.1:443")
	noErr(t, err)
	defer conn.Close()
	exchange(t, origin, conn)
}

// This test always runs in the same main-revision peer binary. Only the separate
// relay process attached to the guest and host sockets changes between arms.
func TestRelayBinaryBulkTransfer(t *testing.T) {
	dir := socketTestDirectory(t)
	relaySocket := filepath.Join(dir, "relay.sock")
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	t.Cleanup(cancel)
	cmd := exec.CommandContext(ctx, os.Getenv("RELAY_BINARY"), "-socket", relaySocket)
	cmd.Stderr = os.Stderr
	owner, err := cmd.StdinPipe()
	noErr(t, err)
	stdout, err := cmd.StdoutPipe()
	noErr(t, err)
	noErr(t, cmd.Start())
	t.Cleanup(func() {
		_ = owner.Close()
		if err := cmd.Wait(); err != nil {
			t.Errorf("relay exit: %v", err)
		}
		if cmd.ProcessState != nil {
			t.Logf("HELPER_CPU %.6f", (cmd.ProcessState.UserTime() + cmd.ProcessState.SystemTime()).Seconds())
		}
	})
	var ready struct {
		Version int
		SSH     string
	}
	noErr(t, json.NewDecoder(stdout).Decode(&ready))
	req(t, ready.Version == 2, "readiness version", ready.Version)
	guest := attachBulkGuest(t, dir, relaySocket)
	origin, err := gonet.ListenTCP(guest, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}), Port: 22}, ipv4.ProtocolNumber)
	noErr(t, err)
	defer origin.Close()
	conn, err := net.DialTimeout("unix", ready.SSH, 3*time.Second)
	noErr(t, err)
	defer conn.Close()
	exchange(t, origin, conn)
}

func attachBulkGuest(t *testing.T, dir, relaySocket string) *stack.Stack {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	local := &net.UnixAddr{Name: filepath.Join(dir, "guest"), Net: "unixgram"}
	remote := &net.UnixAddr{Name: relaySocket, Net: "unixgram"}
	guest, err := net.DialUnix("unixgram", local, remote)
	noErr(t, err)
	noErr(t, guest.SetWriteBuffer(1<<20))
	noErr(t, guest.SetReadBuffer(4<<20))
	_, err = guest.Write([]byte("VFKT"))
	noErr(t, err)
	link := channel.New(256, 1500, tcpip.LinkAddress(guestHardware))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	req(t, s.CreateNIC(1, ethernet.New(link)) == nil, "create guest interface")
	addr := tcpip.AddrFrom4([4]byte{192, 168, 127, 2})
	req(t, s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: addr.WithPrefix()}, stack.AddressProperties{}) == nil, "assign guest address")
	subnet, tcpErr := tcpip.NewSubnet(tcpip.AddrFrom4([4]byte{}), tcpip.MaskFromBytes([]byte{0, 0, 0, 0}))
	req(t, tcpErr == nil, tcpErr)
	s.SetRouteTable([]tcpip.Route{{Destination: subnet, Gateway: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), NIC: 1}})
	var workers sync.WaitGroup
	workers.Go(func() {
		for {
			p := link.ReadContext(ctx)
			if p == nil {
				return
			}
			view := p.ToView()
			_, err := guest.Write(view.AsSlice())
			view.Release()
			p.DecRef()
			if err != nil {
				return
			}
		}
	})
	workers.Go(func() {
		buf := make([]byte, 65536)
		for {
			n, err := guest.Read(buf)
			if err != nil {
				return
			}
			p := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(bytes.Clone(buf[:n]))})
			link.InjectInbound(0, p)
			p.DecRef()
		}
	})
	t.Cleanup(func() {
		cancel()
		guest.Close()
		s.Close()
		s.Wait()
		workers.Wait()
	})
	return s
}

func exchange(t *testing.T, origin net.Listener, conn net.Conn) {
	t.Helper()
	measureExchange(t, origin, conn, 4, nil, nil)
}

func measureExchange(t *testing.T, origin net.Listener, conn net.Conn, transfers int, startRelay, endRelay func()) {
	t.Helper()
	payload := make([]byte, 16<<20)
	for i := range payload {
		payload[i] = byte(i + i/256)
	}
	serverBuffer, clientBuffer := make([]byte, len(payload)), make([]byte, len(payload))
	done := make(chan error, 1)
	go func() {
		peer, err := origin.Accept()
		if err == nil {
			defer peer.Close()
			err = peer.SetDeadline(time.Now().Add(45 * time.Second))
		}
		for i := 0; i <= transfers && err == nil; i++ {
			_, err = io.ReadFull(peer, serverBuffer)
			if err == nil && !bytes.Equal(serverBuffer, payload) {
				err = errors.New("server received different bytes")
			}
			if err == nil {
				_, err = io.Copy(peer, bytes.NewReader(serverBuffer))
			}
		}
		done <- err
	}()
	noErr(t, conn.SetDeadline(time.Now().Add(45*time.Second)))
	var before, after runtime.MemStats
	var elapsed time.Duration
	for i := 0; i <= transfers; i++ {
		if i == 1 {
			if startRelay != nil {
				startRelay()
			}
			runtime.ReadMemStats(&before)
		}
		start := time.Now()
		_, err := io.Copy(conn, bytes.NewReader(payload))
		noErr(t, err)
		_, err = io.ReadFull(conn, clientBuffer)
		duration := time.Since(start)
		noErr(t, err)
		req(t, bytes.Equal(clientBuffer, payload), "client received different bytes")
		if i > 0 {
			elapsed += duration
		}
	}
	runtime.ReadMemStats(&after)
	if endRelay != nil {
		endRelay()
	}
	noErr(t, <-done)
	t.Logf("TRANSFER_RESULT %d %.6f %d %d", 2*transfers*len(payload), elapsed.Seconds(), after.TotalAlloc-before.TotalAlloc, after.Mallocs-before.Mallocs)
}
