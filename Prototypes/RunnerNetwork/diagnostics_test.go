package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/miekg/dns"
	gvisorlog "gvisor.dev/gvisor/pkg/log"
)

var startupPacketLogger = gvisorlog.BasicRateLimitedLogger(time.Second)

func TestNetstackLogsStayOffStderr(t *testing.T) {
	if os.Getenv("YIELDD_RELAY_TEST") == t.Name() {
		startupPacketLogger.Warningf("early logger fixture")
		gvisorlog.Warningf("global logger fixture")
		return
	}
	cmd := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^"+t.Name()+"$")
	cmd.Env = append(os.Environ(), "YIELDD_RELAY_TEST="+t.Name())
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	noErr(t, cmd.Run())
	req(t, stderr.Len() == 0, "netstack wrote to relay diagnostics:", stderr.String())
}

type policyReport struct {
	Event string `json:"event"`
	relayIdentity
	Interval float64                 `json:"interval_seconds"`
	Reasons  map[string]reasonCounts `json:"reasons"`
}

func readPolicyReport(t *testing.T, counts *denialCounters) policyReport {
	t.Helper()
	var buf bytes.Buffer
	counts.write(&buf)
	req(t, !strings.Contains(buf.String(), "private-query"), "guest data leaked into diagnostics")
	return decodePolicyReports(t, buf.Bytes())
}

func decodePolicyReports(t *testing.T, output []byte) policyReport {
	t.Helper()
	res := policyReport{Reasons: make(map[string]reasonCounts)}
	for dec := json.NewDecoder(bytes.NewReader(output)); ; {
		var r denialReport
		err := dec.Decode(&r)
		if errors.Is(err, io.EOF) {
			return res
		}
		noErr(t, err)
		res.Event, res.relayIdentity, res.Interval = r.Event, r.relayIdentity, r.IntervalSeconds
		if r.Reason != "" {
			res.Reasons[r.Reason] = r.reasonCounts
		}
	}
}

func TestDiagnosticsIdentityIntervalsIsolationAndBounds(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		counts := &denialCounters{identity: relayIdentity{Runner: "yieldd-test", Platform: "macos"}, reportedAt: time.Now()}
		handler := newRelayDNS(t.Context(), func(context.Context, string, string) (net.Conn, error) {
			t.Error("local query reached resolver")
			return nil, errDenied
		}, counts)
		for _, name := range []string{"private-query.local.", "PRIVATE-QUERY.local.", "other.local."} {
			q := new(dns.Msg)
			q.SetQuestion(name, dns.TypeA)
			handler.ServeDNS(new(dnsRecorder), q)
		}
		time.Sleep(30 * time.Second)
		r := readPolicyReport(t, counts)
		req(t, r.Runner == "yieldd-test" && r.Platform == "macos" && r.Interval == 30 && r.Event == "relay_policy_totals", r)
		req(t, r.Reasons["dns_local_name"] == (reasonCounts{Total: 3, Interval: 3, Distinct: 2, Repeated: 1}), r.Reasons["dns_local_name"])
		q := new(dns.Msg)
		q.SetQuestion("private-query.local.", dns.TypeA)
		handler.ServeDNS(new(dnsRecorder), q)
		time.Sleep(30 * time.Second)
		req(t, readPolicyReport(t, counts).Reasons["dns_local_name"] == (reasonCounts{Total: 4, Interval: 1, Distinct: 1}), "reset failed")
	})

	c2 := new(denialCounters)
	for i := range 300 {
		c2.record(frameProtocol, []byte(fmt.Sprint(i)))
	}
	h2 := newRelayDNS(t.Context(), nil, c2)
	q2 := new(dns.Msg)
	q2.SetQuestion("printer.local.", dns.TypeA)
	for range 50 {
		h2.ServeDNS(new(dnsRecorder), q2.Copy())
	}
	got2 := readPolicyReport(t, c2).Reasons["dns_local_name"]
	req(t, got2.Distinct == 1 && got2.Repeated == 49 && got2.Untracked == 0, got2)

	c3 := new(denialCounters)
	for i := range maximumTrackedDenials + 20 {
		c3.record(destinationNonPublic, []byte(fmt.Sprint(i)))
	}
	c3.record(destinationNonPublic, []byte("0"))
	req(t, len(c3.seen[destinationNonPublic]) == maximumTrackedDenials, "unbounded tracking")
	got3 := readPolicyReport(t, c3).Reasons["destination_non_public"]
	req(t, got3.Distinct == maximumTrackedDenials && got3.Repeated == 1 && got3.Untracked == 20 && got3.Interval == maximumTrackedDenials+21, got3)
}

func TestDNSAndDestinationDiagnosticsSeparation(t *testing.T) {
	c1 := new(denialCounters)
	h1 := newRelayDNS(t.Context(), func(context.Context, string, string) (net.Conn, error) {
		c1.record(destinationHost, []byte(publicResolver))
		return nil, &deniedDestination{destinationHost}
	}, c1)
	q := new(dns.Msg)
	q.SetQuestion("public.example.", dns.TypeA)
	resp1 := new(dnsRecorder)
	h1.ServeDNS(resp1, q)
	r1 := readPolicyReport(t, c1)
	req(t, resp1.message.Rcode == dns.RcodeServerFailure && r1.Reasons["destination_host"].Total == 1 && r1.Reasons["dns_upstream_failed"].Total == 0, r1)

	c2 := new(denialCounters)
	entered, release := make(chan struct{}, 16), make(chan struct{})
	var once sync.Once
	var wg sync.WaitGroup
	defer func() { once.Do(func() { close(release) }); wg.Wait() }()
	h2 := newRelayDNS(t.Context(), func(context.Context, string, string) (net.Conn, error) {
		entered <- struct{}{}
		<-release
		return nil, errors.New("upstream unavailable")
	}, c2)
	for i := range 16 {
		qi := new(dns.Msg)
		qi.SetQuestion(fmt.Sprintf("host-%d.example.", i), dns.TypeA)
		wg.Add(1)
		go func(msg *dns.Msg) { defer wg.Done(); h2.ServeDNS(new(dnsRecorder), msg) }(qi)
	}
	for range 16 {
		select {
		case <-entered:
		case <-time.After(3 * time.Second):
			t.Fatal("DNS requests did not reach resolver")
		}
	}
	qSat := new(dns.Msg)
	qSat.SetQuestion("host-16.example.", dns.TypeA)
	resp2 := new(dnsRecorder)
	h2.ServeDNS(resp2, qSat)
	req(t, resp2.message.Rcode == dns.RcodeServerFailure, "saturated DNS succeeded")
	once.Do(func() { close(release) })
	wg.Wait()
	r2 := readPolicyReport(t, c2)
	req(t, r2.Reasons["dns_saturated"].Total == 1 && r2.Reasons["dns_upstream_failed"].Total == 16 && len(r2.Reasons) == 2, r2)

	for _, tc := range []struct {
		addr   string
		local  func() ([]netip.Addr, error)
		reason denialReason
	}{
		{"localhost:443", hostAddresses, destinationInvalid},
		{"192.168.1.1:443", hostAddresses, destinationNonPublic},
		{"8.8.8.8:443", func() ([]netip.Addr, error) { return []netip.Addr{netip.MustParseAddr("8.8.8.8")}, nil }, destinationHost},
		{"8.8.8.8:443", func() ([]netip.Addr, error) { return nil, context.DeadlineExceeded }, destinationHostCheck},
	} {
		_, err := permittedDial(t.Context(), "tcp", tc.addr, tc.local, func(context.Context, string, string) (net.Conn, error) {
			t.Error("denied destination dialed")
			return nil, nil
		})
		var d *deniedDestination
		req(t, errors.Is(err, errDenied) && errors.As(err, &d) && d.reason == tc.reason, err)
	}
}

type atomicDiagnosticWrites struct {
	bytes.Buffer
	lengths []int
}

func (w *atomicDiagnosticWrites) Write(b []byte) (int, error) {
	w.lengths = append(w.lengths, len(b))
	return w.Buffer.Write(b)
}

type blockedDiagnostics struct{ entered, release chan struct{} }

func (w blockedDiagnostics) Write(b []byte) (int, error) {
	close(w.entered)
	<-w.release
	return len(b), nil
}

func TestDiagnosticAtomicWritesBlockingIdentityAndShutdownTotals(t *testing.T) {
	counts := &denialCounters{identity: relayIdentity{Runner: strings.Repeat("x", 128), Platform: "macos"}, reportedAt: time.Now().Add(-time.Duration(math.MaxInt64))}
	names := make(map[string]bool)
	for reason, name := range reasonNames {
		req(t, name != "" && !names[name], reason, name)
		names[name] = true
		counts.reasons[reason] = reasonCounts{math.MaxUint64, math.MaxUint64, math.MaxUint64, math.MaxUint64, math.MaxUint64}
	}
	var out atomicDiagnosticWrites
	counts.write(&out)
	req(t, len(out.lengths) == int(denialReasonCount), out.lengths)
	for _, n := range out.lengths {
		req(t, n <= 512, "exceeds atomic pipe limit:", n)
	}
	req(t, len(decodePolicyReports(t, out.Bytes()).Reasons) == int(denialReasonCount), "reason missing")

	c2 := new(denialCounters)
	w := blockedDiagnostics{make(chan struct{}), make(chan struct{})}
	done := make(chan struct{})
	go func() { defer close(done); c2.write(w) }()
	<-w.entered
	defer func() { close(w.release); <-done }()
	updated := make(chan struct{})
	go func() { c2.record(frameIPv6, []byte("frame")); close(updated) }()
	select {
	case <-updated:
	case <-time.After(time.Second):
		t.Fatal("blocked stderr held accounting lock")
	}
	c2.write(io.Discard)

	for _, id := range []relayIdentity{
		{Runner: strings.Repeat("x", 129), Platform: "linux"}, {Runner: "bad\nname", Platform: "linux"},
		{Runner: "yieldd-test", Platform: "unknown"}, {Runner: "yieldd-test"}, {Platform: "macos"},
	} {
		req(t, id.validate() != nil, "unsafe identity accepted", id)
	}
	for _, id := range []relayIdentity{{}, {Runner: "yieldd-test", Platform: "linux"}, {Runner: "yieldd-test", Platform: "macos"}} {
		noErr(t, id.validate())
	}

	c3 := new(denialCounters)
	_, err := outboundDialContext(c3)(t.Context(), "tcp", "127.0.0.1:443")
	req(t, errors.Is(err, errDenied), "loopback allowed", err)
	client, peer := net.Pipe()
	defer client.Close()
	defer peer.Close()
	pipeDone := make(chan struct{})
	go func() { defer close(pipeDone); peer.Write([]byte("invalid frame")); peer.Write(sampleFrame()) }()
	_, err = (filteredConn{client, c3}).Read(make([]byte, 1514))
	noErr(t, err)
	<-pipeDone
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var buf bytes.Buffer
	c3.report(ctx, &buf)
	rep := decodePolicyReports(t, buf.Bytes())
	req(t, rep.Event == "relay_policy_totals" && rep.Reasons["destination_non_public"].Total == 1 && rep.Reasons["frame_malformed"].Total == 1 && len(rep.Reasons) == 2, rep)
}
