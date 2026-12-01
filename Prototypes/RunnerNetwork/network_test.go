package main

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/transport"
	"github.com/containers/gvisor-tap-vsock/pkg/virtualnetwork"
	"github.com/miekg/dns"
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

// A second gVisor stack acts as the guest. Ethernet crosses real datagram sockets,
// exactly as it does at the VZ attachment, without requiring a VM or privileges.
func testNetwork(t *testing.T, dial func(string, string) (net.Conn, error)) (*stack.Stack, *virtualnetwork.VirtualNetwork) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	dir := socketTestDirectory(t)
	a := &net.UnixAddr{Name: filepath.Join(dir, "a"), Net: "unixgram"}
	b := &net.UnixAddr{Name: filepath.Join(dir, "b"), Net: "unixgram"}
	host, err := net.ListenUnixgram("unixgram", a)
	if err != nil {
		t.Fatal(err)
	}
	guest, err := net.DialUnix("unixgram", b, a)
	if err != nil {
		host.Close()
		t.Fatal(err)
	}
	if err := guest.SetWriteBuffer(1 << 20); err != nil {
		t.Fatal(err)
	}
	if err := guest.SetReadBuffer(4 << 20); err != nil {
		t.Fatal(err)
	}
	if _, err := guest.Write([]byte("VFKT")); err != nil {
		t.Fatal(err)
	}
	peer, err := transport.AcceptVfkit(host)
	if err != nil {
		t.Fatal(err)
	}
	link := channel.New(256, 1500, tcpip.LinkAddress(guestHardware))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if err := s.CreateNIC(1, ethernet.New(link)); err != nil {
		t.Fatal(err)
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}).WithPrefix()}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	zero := tcpip.AddrFrom4([4]byte{})
	subnet, tcpErr := tcpip.NewSubnet(zero, tcpip.MaskFromBytes([]byte{0, 0, 0, 0}))
	if tcpErr != nil {
		t.Fatal(tcpErr)
	}
	s.SetRouteTable([]tcpip.Route{{Destination: subnet, Gateway: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), NIC: 1}})
	counts := new(denialCounters)
	v, err := newRelayNetwork(dial, newRelayDNS(ctx, func(_ context.Context, network, address string) (net.Conn, error) { return dial(network, address) }, counts))
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{}, 3)
	go func() {
		defer func() { done <- struct{}{} }()
		_ = v.AcceptVfkit(ctx, filteredConn{peer, counts})
	}()
	go func() {
		defer func() { done <- struct{}{} }()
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
	}()
	go func() {
		defer func() { done <- struct{}{} }()
		buf := make([]byte, 65536)
		for {
			n, err := guest.Read(buf)
			if err != nil {
				return
			}
			p := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), buf[:n]...))})
			link.InjectInbound(0, p)
			p.DecRef()
		}
	}()
	t.Cleanup(func() {
		cancel()
		host.Close()
		guest.Close()
		s.Close()
		s.Wait()
		for range 3 {
			select {
			case <-done:
			case <-time.After(3 * time.Second):
				t.Error("relay goroutine did not stop")
			}
		}
	})
	return s, v
}

func guestDial(ctx context.Context, s *stack.Stack, address string) (net.Conn, error) {
	endpoint, err := netip.ParseAddrPort(address)
	if err != nil {
		return nil, err
	}
	conn, err := gonet.DialContextTCP(ctx, s, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(endpoint.Addr().As4()), Port: endpoint.Port()}, ipv4.ProtocolNumber)
	if err != nil {
		return nil, err
	}
	return conn, nil
}

func TestPacketsReachPolicyAndCannotDialHost(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	// Establish the positive control from the real host first.
	control, err := net.Dial("tcp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	control.Close()
	accepted, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	accepted.Close()
	// Model a public host interface without requiring a LAN adapter. If the
	// policy regresses, the injected host dial reaches the real local fixture,
	// never the Internet. Guest loopback is handled inside the guest stack.
	hostIP := netip.MustParseAddr("8.8.8.8")
	_, port, err := net.SplitHostPort(listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	decisions := make(chan error, 4)
	s, _ := testNetwork(t, func(network, address string) (net.Conn, error) {
		c, err := permittedDial(t.Context(), network, address,
			func() ([]netip.Addr, error) { return []netip.Addr{hostIP}, nil },
			func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "tcp4", listener.Addr().String())
			})
		decisions <- err
		return c, err
	})
	for _, address := range []string{hostIP.String(), "192.168.3.1"} {
		ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
		defer cancel()
		c, err := guestDial(ctx, s, net.JoinHostPort(address, port))
		if c != nil {
			c.Close()
		}
		if err == nil {
			t.Fatal("guest reached host listener", address)
		}
		select {
		case decision := <-decisions:
			if !errors.Is(decision, errDenied) {
				t.Fatal(address, decision)
			}
		case <-ctx.Done():
			t.Fatal("packet never reached policy; timeout is not enforcement evidence", address)
		}
	}
}

func testOutboundDial(ctx context.Context, counts *denialCounters) func(string, string) (net.Conn, error) {
	dial := outboundDialContext(counts)
	return func(network, address string) (net.Conn, error) { return dial(ctx, network, address) }
}

func TestHostCanConnectIntoGuest(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	s, v := testNetwork(t, testOutboundDial(t.Context(), new(denialCounters)))
	listener, err := gonet.ListenTCP(s, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}), Port: 22}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	c, err := v.DialContextTCP(ctx, guestIP+":22")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	peer, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer peer.Close()
	if _, err := peer.Write([]byte("SSH-prototype\n")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 14)
	if _, err := io.ReadFull(c, buf); err != nil || string(buf) != "SSH-prototype\n" {
		t.Fatalf("%q %v", buf, err)
	}
}

func TestGuestUDPToPrivateDestinationIsDenied(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	decisions := make(chan error, 1)
	s, _ := testNetwork(t, func(network, address string) (net.Conn, error) {
		conn, err := testOutboundDial(t.Context(), new(denialCounters))(network, address)
		select {
		case decisions <- err:
		default:
		}
		return conn, err
	})
	conn, err := gonet.DialUDP(s, nil, &tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{10, 0, 0, 1}), Port: 12345}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := conn.Write([]byte("test")); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-decisions:
		if !errors.Is(err, errDenied) {
			t.Fatalf("private UDP reached a host socket: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("packet did not reach the forwarding policy")
	}
}

func TestPublicHTTPS(t *testing.T) {
	if os.Getenv("YIELDD_NETWORK_LIVE") != "1" {
		t.Skip("set YIELDD_NETWORK_LIVE=1 for public HTTPS over the packet relay")
	}
	if runInRelayProcess(t) {
		return
	}
	s, _ := testNetwork(t, testOutboundDial(t.Context(), new(denialCounters)))
	dnsConn, err := gonet.DialUDP(s, nil, &tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), Port: 53}, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer dnsConn.Close()
	query := new(dns.Msg)
	query.SetQuestion("github.com.", dns.TypeA)
	answer, _, err := (&dns.Client{Timeout: 5 * time.Second}).ExchangeWithConnContext(t.Context(), query, &dns.Conn{Conn: dnsConn})
	if err != nil {
		t.Fatal(err)
	}
	var publicAddress netip.Addr
	for _, record := range answer.Answer {
		if a, ok := record.(*dns.A); ok {
			publicAddress = netip.MustParseAddr(a.A.String())
			break
		}
	}
	if !publicAddress.IsValid() {
		t.Fatal("guest DNS returned no IPv4 address")
	}
	transport := &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12}, DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
		return guestDial(ctx, s, net.JoinHostPort(publicAddress.String(), "443"))
	}}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 15 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Get("https://github.com/")
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != 200 {
		t.Fatal(response.Status)
	}
	if !strings.Contains(response.Header.Get("Content-Type"), "text/html") {
		t.Fatal("unexpected response")
	}
}

func TestAcceptVfkitRawEthernetFirstFrameAndTCPBurst(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	dir := socketTestDirectory(t)
	a, b := &net.UnixAddr{Name: filepath.Join(dir, "a"), Net: "unixgram"}, &net.UnixAddr{Name: filepath.Join(dir, "b"), Net: "unixgram"}
	host, err := net.ListenUnixgram("unixgram", a)
	if err != nil {
		t.Fatal(err)
	}
	defer host.Close()
	guest, err := net.DialUnix("unixgram", b, a)
	if err != nil {
		t.Fatal(err)
	}
	defer guest.Close()
	arpFrame := make([]byte, 42)
	copy(arpFrame[0:6], []byte{0xff, 0xff, 0xff, 0xff, 0xff, 0xff})
	copy(arpFrame[6:12], guestHardware)
	arpFrame[12], arpFrame[13], arpFrame[15], arpFrame[16], arpFrame[18], arpFrame[19], arpFrame[21] = 0x08, 0x06, 0x01, 0x08, 6, 4, 0x01
	copy(arpFrame[22:28], guestHardware)
	copy(arpFrame[28:32], []byte{192, 168, 127, 2})
	copy(arpFrame[38:42], []byte{192, 168, 127, 1})
	if _, err := guest.Write(arpFrame); err != nil {
		t.Fatal(err)
	}
	peer, err := transport.AcceptVfkit(host)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	counts := new(denialCounters)
	dialCtx := outboundDialContext(counts)
	dial := func(network, address string) (net.Conn, error) { return dialCtx(ctx, network, address) }
	v, err := newRelayNetwork(dial, newRelayDNS(ctx, dialCtx, counts))
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { defer close(done); _ = v.AcceptVfkit(ctx, filteredConn{peer, counts}) }()
	defer func() { cancel(); host.Close(); <-done }()
	_ = guest.SetReadDeadline(time.Now().Add(3 * time.Second))
	reply := make([]byte, 1514)
	n, err := guest.Read(reply)
	if err != nil || n < 42 || reply[12] != 0x08 || reply[13] != 0x06 || reply[21] != 0x02 {
		t.Fatalf("unexpected ARP reply (n=%d err=%v)", n, err)
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				var buf [4]byte
				if _, err := io.ReadFull(conn, buf[:]); err == nil {
					_, _ = conn.Write(buf[:])
				}
			}(c)
		}
	}()
	s, _ := testNetwork(t, func(string, string) (net.Conn, error) { return net.Dial("tcp4", ln.Addr().String()) })
	{
		wctx, wcancel := context.WithTimeout(t.Context(), 3*time.Second)
		defer wcancel()
		wc, err := guestDial(wctx, s, "140.82.121.4:443")
		if err != nil {
			t.Fatal(err)
		}
		_ = wc.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err := wc.Write([]byte("ping")); err != nil {
			t.Fatal(err)
		}
		var buf [4]byte
		if _, err := io.ReadFull(wc, buf[:]); err != nil {
			t.Fatal(err)
		}
		wc.Close()
	}
	start := time.Now()
	var wg sync.WaitGroup
	errs := make(chan error, 32)
	for range 32 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			cctx, ccancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer ccancel()
			c, err := guestDial(cctx, s, "140.82.121.4:443")
			if err != nil {
				errs <- err
				return
			}
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(3 * time.Second))
			if _, err := c.Write([]byte("ping")); err != nil {
				errs <- err
				return
			}
			var buf [4]byte
			if _, err := io.ReadFull(c, buf[:]); err != nil {
				errs <- err
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	if elapsed := time.Since(start); elapsed >= 2*time.Second {
		t.Fatalf("32 concurrent TCP dials stalled: %v", elapsed)
	}
}
