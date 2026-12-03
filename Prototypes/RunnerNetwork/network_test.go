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

func testNetwork(t *testing.T, dial func(string, string) (net.Conn, error)) (*stack.Stack, *virtualnetwork.VirtualNetwork) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	dir := socketTestDirectory(t)
	a, b := &net.UnixAddr{Name: filepath.Join(dir, "a"), Net: "unixgram"}, &net.UnixAddr{Name: filepath.Join(dir, "b"), Net: "unixgram"}
	host, err := net.ListenUnixgram("unixgram", a)
	noErr(t, err)
	guest, err := net.DialUnix("unixgram", b, a)
	if err != nil {
		host.Close()
		t.Fatal(err)
	}
	noErr(t, guest.SetWriteBuffer(1<<20))
	noErr(t, guest.SetReadBuffer(4<<20))
	_, err = guest.Write([]byte("VFKT"))
	noErr(t, err)
	peer, err := transport.AcceptVfkit(host)
	noErr(t, err)
	link := channel.New(256, 1500, tcpip.LinkAddress(guestHardware))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	req(t, s.CreateNIC(1, ethernet.New(link)) == nil, "CreateNIC failed")
	req(t, s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}).WithPrefix()}, stack.AddressProperties{}) == nil, "AddProtocolAddress failed")
	subnet, tcpErr := tcpip.NewSubnet(tcpip.AddrFrom4([4]byte{}), tcpip.MaskFromBytes([]byte{0, 0, 0, 0}))
	req(t, tcpErr == nil, tcpErr)
	s.SetRouteTable([]tcpip.Route{{Destination: subnet, Gateway: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), NIC: 1}})
	counts := new(denialCounters)
	v, err := newRelayNetwork(dial, newRelayDNS(ctx, func(_ context.Context, network, address string) (net.Conn, error) { return dial(network, address) }, counts))
	noErr(t, err)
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
	ep, err := netip.ParseAddrPort(address)
	if err != nil {
		return nil, err
	}
	conn, err := gonet.DialContextTCP(ctx, s, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(ep.Addr().As4()), Port: ep.Port()}, ipv4.ProtocolNumber)
	if err != nil {
		return nil, err
	}
	return conn, nil
}

func TestPacketsReachPolicyAndCannotDialHost(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	noErr(t, err)
	defer ln.Close()
	ctrl, err := net.Dial("tcp4", ln.Addr().String())
	noErr(t, err)
	ctrl.Close()
	acc, err := ln.Accept()
	noErr(t, err)
	acc.Close()

	hostIP := netip.MustParseAddr("8.8.8.8")
	_, port, err := net.SplitHostPort(ln.Addr().String())
	noErr(t, err)
	decisions := make(chan error, 4)
	s, _ := testNetwork(t, func(network, address string) (net.Conn, error) {
		c, err := permittedDial(t.Context(), network, address,
			func() ([]netip.Addr, error) { return []netip.Addr{hostIP}, nil },
			func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "tcp4", ln.Addr().String())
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
		req(t, err != nil, "guest reached host listener", address)
		select {
		case dec := <-decisions:
			req(t, errors.Is(dec, errDenied), address, dec)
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
	ln, err := gonet.ListenTCP(s, tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 2}), Port: 22}, ipv4.ProtocolNumber)
	noErr(t, err)
	defer ln.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	c, err := v.DialContextTCP(ctx, guestIP+":22")
	noErr(t, err)
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	peer, err := ln.Accept()
	noErr(t, err)
	defer peer.Close()
	_, err = peer.Write([]byte("SSH-prototype\n"))
	noErr(t, err)
	buf := make([]byte, 14)
	_, err = io.ReadFull(c, buf)
	req(t, err == nil && string(buf) == "SSH-prototype\n", string(buf), err)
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
	noErr(t, err)
	defer conn.Close()
	_, err = conn.Write([]byte("test"))
	noErr(t, err)
	select {
	case err := <-decisions:
		req(t, errors.Is(err, errDenied), "private UDP reached a host socket:", err)
	case <-time.After(3 * time.Second):
		t.Fatal("packet did not reach the forwarding policy")
	}
}

func TestGuestUDPForwardsEmptyDatagrams(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	origin, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	noErr(t, err)
	defer origin.Close()
	s, _ := testNetwork(t, func(network, _ string) (net.Conn, error) {
		return net.Dial(network, origin.LocalAddr().String())
	})
	guest, err := gonet.DialUDP(s, nil, &tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 0, 2, 1}), Port: 443}, ipv4.ProtocolNumber)
	noErr(t, err)
	defer guest.Close()
	deadline := time.Now().Add(3 * time.Second)
	noErr(t, origin.SetDeadline(deadline))
	noErr(t, guest.SetDeadline(deadline))

	var buf [32]byte
	for _, payload := range []string{"before", "", "after"} {
		_, err := guest.Write([]byte(payload))
		noErr(t, err)
		n, peer, err := origin.ReadFromUDP(buf[:])
		noErr(t, err)
		req(t, string(buf[:n]) == payload, "wrong datagram at origin", string(buf[:n]))
		_, err = origin.WriteToUDP(buf[:n], peer)
		noErr(t, err)
		n, err = guest.Read(buf[:])
		noErr(t, err)
		req(t, string(buf[:n]) == payload, "wrong datagram at guest", string(buf[:n]))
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
	noErr(t, err)
	defer dnsConn.Close()
	q := new(dns.Msg)
	q.SetQuestion("github.com.", dns.TypeA)
	ans, _, err := (&dns.Client{Timeout: 5 * time.Second}).ExchangeWithConnContext(t.Context(), q, &dns.Conn{Conn: dnsConn})
	noErr(t, err)
	var pub netip.Addr
	for _, r := range ans.Answer {
		if a, ok := r.(*dns.A); ok {
			pub = netip.MustParseAddr(a.A.String())
			break
		}
	}
	req(t, pub.IsValid(), "guest DNS returned no IPv4 address")
	tr := &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12}, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return guestDial(ctx, s, net.JoinHostPort(pub.String(), "443"))
	}}
	defer tr.CloseIdleConnections()
	resp, err := (&http.Client{Transport: tr, Timeout: 15 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}).Get("https://github.com/")
	noErr(t, err)
	defer resp.Body.Close()
	req(t, resp.StatusCode == 200 && strings.Contains(resp.Header.Get("Content-Type"), "text/html"), resp.Status)
}

func TestAcceptVfkitRawEthernetFirstFrameAndTCPBurst(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	// 1. Raw Ethernet ARP first frame (no legacy "VFKT" banner) over connected unixgram socket.
	dir := socketTestDirectory(t)
	a, b := &net.UnixAddr{Name: filepath.Join(dir, "a"), Net: "unixgram"}, &net.UnixAddr{Name: filepath.Join(dir, "b"), Net: "unixgram"}
	host, err := net.ListenUnixgram("unixgram", a)
	noErr(t, err)
	defer host.Close()
	guest, err := net.DialUnix("unixgram", b, a)
	noErr(t, err)
	defer guest.Close()
	arpFrame := make([]byte, 42)
	copy(arpFrame[0:6], []byte{0xff, 0xff, 0xff, 0xff, 0xff, 0xff})
	copy(arpFrame[6:12], guestHardware)
	arpFrame[12], arpFrame[13], arpFrame[15], arpFrame[16], arpFrame[18], arpFrame[19], arpFrame[21] = 0x08, 0x06, 0x01, 0x08, 6, 4, 0x01
	copy(arpFrame[22:28], guestHardware)
	copy(arpFrame[28:32], []byte{192, 168, 127, 2})
	copy(arpFrame[38:42], []byte{192, 168, 127, 1})
	_, err = guest.Write(arpFrame)
	noErr(t, err)
	peer, err := transport.AcceptVfkit(host)
	noErr(t, err)
	ctx, cancel := context.WithCancel(t.Context())
	counts := new(denialCounters)
	dialCtx := outboundDialContext(counts)
	dial := func(network, address string) (net.Conn, error) { return dialCtx(ctx, network, address) }
	v, err := newRelayNetwork(dial, newRelayDNS(ctx, dialCtx, counts))
	noErr(t, err)
	done := make(chan struct{})
	go func() { defer close(done); _ = v.AcceptVfkit(ctx, filteredConn{peer, counts}) }()
	defer func() { cancel(); host.Close(); <-done }()
	_ = guest.SetReadDeadline(time.Now().Add(3 * time.Second))
	reply := make([]byte, 1514)
	n, err := guest.Read(reply)
	req(t, err == nil && n >= 42 && reply[12] == 0x08 && reply[13] == 0x06 && reply[21] == 0x02, n, err)

	// 2. 32 concurrent outbound guest TCP connections complete without SYN-drop stalls (maxInFlight=128).
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	noErr(t, err)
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
	// Warm up ARP for gatewayIP before the 32-way burst so gVisor does not drop cold SYNs waiting on ARP.
	{
		wctx, wcancel := context.WithTimeout(t.Context(), 3*time.Second)
		defer wcancel()
		wc, err := guestDial(wctx, s, "140.82.121.4:443")
		noErr(t, err)
		_ = wc.SetDeadline(time.Now().Add(3 * time.Second))
		_, err = wc.Write([]byte("ping"))
		noErr(t, err)
		var buf [4]byte
		_, err = io.ReadFull(wc, buf[:])
		noErr(t, err)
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
	req(t, time.Since(start) < 2*time.Second, "32 concurrent TCP dials stalled:", time.Since(start))
}
