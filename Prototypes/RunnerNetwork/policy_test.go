package main

import (
	"context"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"testing"
)

func sampleFrame() []byte {
	f := make([]byte, 54)
	copy(f[:6], []byte{2, 0, 0, 0, 0, 1})
	copy(f[6:12], guestHardware)
	binary.BigEndian.PutUint16(f[12:14], 0x0800)
	f[14] = 0x45
	binary.BigEndian.PutUint16(f[16:18], 40)
	f[23] = 6
	copy(f[26:30], guestAddress)
	copy(f[30:34], []byte{8, 8, 8, 8})
	return f
}

func TestFrameAndARPBoundary(t *testing.T) {
	_, valid := frameRejection(sampleFrame())
	req(t, valid, "valid IPv4 frame denied")
	for _, tc := range []struct {
		name   string
		mutate func([]byte) []byte
		reason denialReason
	}{
		{"short", func(b []byte) []byte { return b[:13] }, frameMalformed},
		{"oversize", func(b []byte) []byte { return append(b, make([]byte, 1514)...) }, frameMalformed},
		{"spoofed MAC", func(b []byte) []byte { b[6] = 4; return b }, frameIdentity},
		{"spoofed IP", func(b []byte) []byte { b[26] = 8; return b }, frameIdentity},
		{"IPv6", func(b []byte) []byte { b[12], b[13] = 0x86, 0xdd; return b }, frameIPv6},
		{"VLAN", func(b []byte) []byte { b[12], b[13] = 0x81, 0; return b }, frameProtocol},
		{"fragment", func(b []byte) []byte { b[20] = 0x20; return b }, frameFragment},
		{"options", func(b []byte) []byte { b[14] = 0x46; return b }, frameOptions},
		{"wrong IP version", func(b []byte) []byte { b[14] = 0x65; return b }, frameMalformed},
		{"short IP header", func(b []byte) []byte { b[14] = 0x44; return b }, frameMalformed},
		{"truncated IP options", func(b []byte) []byte { b[14] = 0x4f; return b }, frameMalformed},
		{"options exceed IP size", func(b []byte) []byte { b[14], b[17] = 0x46, 20; return b }, frameMalformed},
		{"ICMP", func(b []byte) []byte { b[23] = 1; return b }, frameProtocol},
	} {
		reason, ok := frameRejection(tc.mutate(sampleFrame()))
		req(t, !ok && reason == tc.reason, tc.name, reason, tc.reason)
	}
	for _, tc := range []struct {
		name   string
		edit   func([]byte)
		reason denialReason
	}{
		{"neighbor", func(p []byte) { p[27] = 3 }, frameNeighbor},
		{"unsupported operation", func(p []byte) { p[7] = 3 }, frameProtocol},
		{"sender hardware", func(p []byte) { p[8] = 4 }, frameIdentity},
		{"sender address", func(p []byte) { p[17] = 3 }, frameIdentity},
	} {
		f := make([]byte, 42)
		copy(f[6:12], guestHardware)
		binary.BigEndian.PutUint16(f[12:14], 0x0806)
		p := f[14:]
		copy(p, []byte{0, 1, 8, 0, 6, 4, 0, 1})
		copy(p[8:14], guestHardware)
		copy(p[14:18], guestAddress)
		copy(p[24:28], gatewayAddress)
		_, ok := frameRejection(f)
		req(t, ok, "valid gateway ARP rejected")
		tc.edit(p)
		reason, ok := frameRejection(f)
		req(t, !ok && reason == tc.reason, tc.name, reason, tc.reason)
	}
}

func FuzzFrameBoundary(f *testing.F) {
	f.Add(sampleFrame())
	f.Add([]byte{})
	f.Fuzz(func(_ *testing.T, data []byte) { frameRejection(data) })
}

func TestDestinationPolicyAndDialBoundary(t *testing.T) {
	for _, addr := range []string{
		"0.1.2.3", "10.0.0.1", "100.64.0.1", "127.0.0.1", "169.254.169.254",
		"172.16.1.1", "192.168.3.213", "192.168.127.1", "192.168.127.2",
		"192.0.0.8", "192.0.2.1", "192.88.99.1", "198.18.0.1", "198.51.100.1",
		"203.0.113.1", "224.0.0.1", "255.255.255.255", "240.0.0.1",
		"::", "::1", "::ffff:8.8.8.8", "fe80::1", "fd00::1", "64:ff9b::a00:1", "2001:4860:4860::8888",
	} {
		req(t, !publicDestination(netip.MustParseAddr(addr)), "permitted restricted:", addr)
	}
	req(t, publicDestination(netip.MustParseAddr("8.8.8.8")), "rejected public")

	client, peer := net.Pipe()
	defer client.Close()
	defer peer.Close()
	var conns int
	dial := func(_ context.Context, network, addr string) (net.Conn, error) {
		conns++
		req(t, network == "tcp4" && addr == "8.8.8.8:443", network, addr)
		return client, nil
	}
	var addrs []netip.Addr
	local := func() ([]netip.Addr, error) { return addrs, nil }
	for _, addr := range []string{"localhost:443", "127.1:443", "2130706433:443", "0x7f000001:443", "[::ffff:127.0.0.1]:443", "127.0.0.1:443", "8.8.8.8:0"} {
		_, err := permittedDial(t.Context(), "tcp", addr, local, dial)
		req(t, errors.Is(err, errDenied), addr, err)
	}
	req(t, conns == 0, "dialed denied address")
	failure := errors.New("interface enumeration failed")
	_, err := permittedDial(t.Context(), "tcp", "8.8.8.8:443", func() ([]netip.Addr, error) { return nil, failure }, dial)
	req(t, errors.Is(err, failure) && conns == 0, "failed open")
	_, err = permittedDial(t.Context(), "tcp", "8.8.8.8:443", local, dial)
	req(t, err == nil && conns == 1, err, conns)
	addrs = []netip.Addr{netip.MustParseAddr("8.8.8.8")}
	_, err = permittedDial(t.Context(), "tcp", "8.8.8.8:443", local, dial)
	req(t, errors.Is(err, errDenied) && conns == 1, "permitted host addr", err)

	for _, addr := range []string{"10.0.0.1:443", "127.0.0.1:443", "169.254.169.254:80", "192.168.3.1:53", "224.0.0.1:53", "198.51.100.1:443", "[::1]:443", "[::ffff:8.8.8.8]:443"} {
		_, err := permittedDial(t.Context(), "tcp", addr,
			func() ([]netip.Addr, error) { t.Error("enumerated interfaces"); return nil, nil },
			func(context.Context, string, string) (net.Conn, error) {
				t.Error("dialed forbidden")
				return nil, errDenied
			})
		req(t, errors.Is(err, errDenied), addr, err)
	}
}
