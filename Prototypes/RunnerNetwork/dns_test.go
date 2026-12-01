package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/miekg/dns"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
)

func TestGuestDNSUsesOnlyCheckedPublicResolver(t *testing.T) {
	if runInRelayProcess(t) {
		return
	}
	queries := make(chan dns.Question, 2)
	s, _ := testNetwork(t, func(network, address string) (net.Conn, error) {
		if network != "tcp" || address != publicResolver {
			t.Errorf("DNS used unexpected destination: %s %s", network, address)
		}
		return permittedDial(t.Context(), network, address, func() ([]netip.Addr, error) { return nil, nil },
			func(_ context.Context, network, address string) (net.Conn, error) {
				if network != "tcp4" || address != publicResolver {
					t.Errorf("DNS bypassed numeric destination validation: %s %s", network, address)
				}
				client, server := net.Pipe()
				done := make(chan struct{})
				t.Cleanup(func() { client.Close(); server.Close(); <-done })
				go func() {
					defer close(done)
					defer server.Close()
					server.SetDeadline(time.Now().Add(3 * time.Second))
					wire := &dns.Conn{Conn: server}
					query, err := wire.ReadMsg()
					if err != nil {
						t.Error(err)
						return
					}
					queries <- query.Question[0]
					answer := new(dns.Msg)
					answer.SetReply(query)
					answer.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: query.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.IPv4(8, 8, 8, 8)}}
					if err := wire.WriteMsg(answer); err != nil {
						t.Error(err)
					}
				}()
				return client, nil
			})
	})
	for _, transport := range []string{"udp", "tcp"} {
		var connection net.Conn
		var err error
		if transport == "udp" {
			connection, err = gonet.DialUDP(s, nil, &tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), Port: 53}, ipv4.ProtocolNumber)
		} else {
			connection, err = guestDial(t.Context(), s, gatewayIP+":53")
		}
		if err != nil {
			t.Fatal(err)
		}
		query := new(dns.Msg)
		query.SetQuestion("public.example.", dns.TypeA)
		answer, _, err := (&dns.Client{Timeout: 3 * time.Second}).ExchangeWithConnContext(t.Context(), query, &dns.Conn{Conn: connection})
		connection.Close()
		if err != nil || answer == nil || len(answer.Answer) != 1 {
			t.Fatalf("%s DNS response: %v %v", transport, answer, err)
		}
		select {
		case got := <-queries:
			if got != query.Question[0] {
				t.Fatalf("upstream question changed: %v", got)
			}
		case <-time.After(time.Second):
			t.Fatal("guest DNS did not cross the checked dial")
		}
	}
	// Exercise rejection through the installed gateway DNS handler, not only
	// the handler's direct unit tests.
	connection, err := guestDial(t.Context(), s, gatewayIP+":53")
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	query := new(dns.Msg)
	query.SetQuestion("private.local.", dns.TypeTXT)
	answer, _, err := (&dns.Client{Timeout: 3 * time.Second}).ExchangeWithConnContext(t.Context(), query, &dns.Conn{Conn: connection})
	if err != nil || answer == nil || answer.Rcode != dns.RcodeRefused {
		t.Fatalf("gateway did not refuse local TXT query: %v %v", answer, err)
	}
	select {
	case got := <-queries:
		t.Fatalf("rejected query reached upstream: %v", got)
	default:
	}
}

func TestDNSRejectsLocalNamesAndUnneededTypes(t *testing.T) {
	counts := new(denialCounters)
	handler := newRelayDNS(t.Context(), func(context.Context, string, string) (net.Conn, error) {
		t.Error("rejected DNS query reached a host socket")
		return nil, errDenied
	}, counts)
	for _, test := range []struct {
		name string
		kind uint16
	}{
		{"printer.local.", dns.TypeA}, {"host.LOCAL.", dns.TypeA},
		{"printer.", dns.TypeA}, {"service.localhost.", dns.TypeA}, {"home.arpa.", dns.TypeA},
		{"host.home.arpa.", dns.TypeA}, {"public.example.", dns.TypeTXT},
		{"public.example.", dns.TypeCNAME}, {"public.example.", dns.TypeMX},
		{"public.example.", dns.TypeNS}, {"public.example.", dns.TypeSRV}, {"public.example.", dns.TypeANY},
	} {
		query := new(dns.Msg)
		query.SetQuestion(test.name, test.kind)
		response := new(dnsRecorder)
		handler.ServeDNS(response, query)
		if response.message == nil || response.message.Rcode != dns.RcodeRefused {
			t.Errorf("%s %d was not refused: %v", test.name, test.kind, response.message)
		}
	}
	var rejected uint64
	report := readPolicyReport(t, counts)
	for _, reason := range []string{"dns_malformed", "dns_local_name", "dns_record_type"} {
		rejected += report.Reasons[reason].Total
	}
	if rejected != 12 {
		t.Fatal("missing DNS denial counts", rejected)
	}
	query := new(dns.Msg)
	query.SetQuestion("public.example.", dns.TypeAAAA)
	response := new(dnsRecorder)
	handler.ServeDNS(response, query)
	if response.message == nil || response.message.Rcode != dns.RcodeSuccess || len(response.message.Answer) != 0 {
		t.Fatal("IPv4-only service did not return AAAA NODATA")
	}
}

func TestDNSFailsClosedWhenResolverIsAHostAddress(t *testing.T) {
	handler := newRelayDNS(t.Context(), func(ctx context.Context, network, address string) (net.Conn, error) {
		return permittedDial(ctx, network, address,
			func() ([]netip.Addr, error) { return []netip.Addr{netip.MustParseAddr("1.1.1.1")}, nil },
			func(context.Context, string, string) (net.Conn, error) {
				t.Error("dialed a host address")
				return nil, errDenied
			})
	}, new(denialCounters))
	query := new(dns.Msg)
	query.SetQuestion("public.example.", dns.TypeA)
	response := new(dnsRecorder)
	handler.ServeDNS(response, query)
	if response.message == nil || response.message.Rcode != dns.RcodeServerFailure {
		t.Fatal("resolver policy failure was not returned to the guest")
	}
}

type dnsRecorder struct{ message *dns.Msg }

func (r *dnsRecorder) WriteMsg(m *dns.Msg) error { r.message = m.Copy(); return nil }
func (*dnsRecorder) LocalAddr() net.Addr         { return &net.UDPAddr{} }
func (*dnsRecorder) RemoteAddr() net.Addr        { return &net.UDPAddr{} }
func (*dnsRecorder) Write([]byte) (int, error)   { panic("unexpected raw DNS write") }
func (*dnsRecorder) Close() error                { return nil }
func (*dnsRecorder) TsigStatus() error           { return nil }
func (*dnsRecorder) TsigTimersOnly(bool)         {}
func (*dnsRecorder) Hijack()                     {}

func serveMockDNS(t *testing.T, respond func(*dns.Msg) *dns.Msg) (string, *atomic.Int32, *atomic.Int32) {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var conns, queries atomic.Int32
	var wg sync.WaitGroup
	t.Cleanup(func() { ln.Close(); wg.Wait() })
	wg.Add(1)
	go func() {
		defer wg.Done()
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			conns.Add(1)
			wg.Add(1)
			go func(conn net.Conn) {
				defer wg.Done()
				defer conn.Close()
				wire := &dns.Conn{Conn: conn}
				for {
					_ = conn.SetReadDeadline(time.Now().Add(6 * time.Second))
					q, err := wire.ReadMsg()
					if err != nil {
						return
					}
					queries.Add(1)
					if resp := respond(q); resp != nil {
						_ = wire.WriteMsg(resp)
					} else {
						return
					}
				}
			}(c)
		}
	}()
	return ln.Addr().String(), &conns, &queries
}

func aRR(name string, ttl uint32, ip byte) dns.RR {
	return &dns.A{Hdr: dns.RR_Header{Name: name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: ttl}, A: net.IPv4(198, 51, 100, ip)}
}

func cnameRR(name, target string, ttl uint32) dns.RR {
	return &dns.CNAME{Hdr: dns.RR_Header{Name: name, Rrtype: dns.TypeCNAME, Class: dns.ClassINET, Ttl: ttl}, Target: target}
}

func TestDNSCacheValidationCoalescingAndPooling(t *testing.T) {
	tooMany := make([]dns.RR, maxDNSCacheAnswerRRs+1)
	for i := range tooMany {
		tooMany[i] = aRR("a.example.", 60, byte(i+1))
	}
	for _, tc := range []struct {
		name string
		ans  *dns.Msg
		want time.Duration
	}{
		{"clamped_a", &dns.Msg{Answer: []dns.RR{aRR("a.example.", 600, 1)}}, maxDNSCacheTTL},
		{"cname_chain", &dns.Msg{Answer: []dns.RR{cnameRR("a.example.", "b.example.", 120), aRR("b.example.", 45, 2)}}, 45 * time.Second},
		{"cyclic_cname", &dns.Msg{Answer: []dns.RR{cnameRR("a.example.", "b.example.", 60), cnameRR("b.example.", "a.example.", 60), aRR("a.example.", 60, 1)}}, 0},
		{"cname_only_nodata", &dns.Msg{Answer: []dns.RR{cnameRR("a.example.", "b.example.", 60)}}, 0},
		{"unmatched_owner", &dns.Msg{Answer: []dns.RR{aRR("other.example.", 60, 1)}}, 0},
		{"rfc2181_high_bit", &dns.Msg{Answer: []dns.RR{aRR("a.example.", 0x8000003c, 1)}}, 0},
		{"zero_ttl", &dns.Msg{Answer: []dns.RR{aRR("a.example.", 0, 1)}}, 0},
		{"truncated", &dns.Msg{MsgHdr: dns.MsgHdr{Truncated: true}, Answer: []dns.RR{aRR("a.example.", 60, 1)}}, 0},
		{"too_many_rrs", &dns.Msg{Answer: tooMany}, 0},
	} {
		if got := cacheableTTL("a.example.", tc.ans); got != tc.want {
			t.Fatalf("%s: got %v want %v", tc.name, got, tc.want)
		}
	}

	var dropOnce atomic.Bool
	addr, conns, queries := serveMockDNS(t, func(q *dns.Msg) *dns.Msg {
		if q.Question[0].Name == "slow.example." {
			time.Sleep(2200 * time.Millisecond)
		}
		if q.Question[0].Name == "drop.example." && dropOnce.CompareAndSwap(true, false) {
			return nil
		}
		ans := new(dns.Msg)
		ans.SetReply(q)
		ans.Answer = []dns.RR{aRR(q.Question[0].Name, 60, 9)}
		return ans
	})
	var denyResolver atomic.Bool
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	counts := new(denialCounters)
	r := newRelayDNS(ctx, func(dialCtx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(dialCtx, "tcp4", addr)
	}, counts)
	r.hostAddrs = func() ([]netip.Addr, error) {
		if denyResolver.Load() {
			return []netip.Addr{publicResolverAddr}, nil
		}
		return nil, nil
	}
	ask := func(name string) *dns.Msg {
		q, rec := new(dns.Msg), new(dnsRecorder)
		q.SetQuestion(name, dns.TypeA)
		r.ServeDNS(rec, q)
		return rec.message
	}
	if ask("one.example.").Rcode != dns.RcodeSuccess || ask("ONE.EXAMPLE.").Rcode != dns.RcodeSuccess {
		t.Fatal("cache hit failed")
	}
	if queries.Load() != 1 || conns.Load() != 1 {
		t.Fatalf("expected 1 cached query on 1 conn, got queries=%d conns=%d", queries.Load(), conns.Load())
	}
	if ask("two.example.").Rcode != dns.RcodeSuccess || conns.Load() != 1 || queries.Load() != 2 {
		t.Fatalf("expected pooled TCP reuse, got queries=%d conns=%d", queries.Load(), conns.Load())
	}
	if ask("slow.example.").Rcode != dns.RcodeSuccess || conns.Load() != 1 || queries.Load() != 3 {
		t.Fatalf("expected >2s response on reused pooled conn without retry, got queries=%d conns=%d", queries.Load(), conns.Load())
	}
	dropOnce.Store(true)
	if ask("drop.example.").Rcode != dns.RcodeSuccess || conns.Load() != 2 {
		t.Fatalf("expected fresh dial retry after closed peer, got conns=%d", conns.Load())
	}
	denyResolver.Store(true)
	if ask("blocked.example.").Rcode != dns.RcodeServerFailure {
		t.Fatal("expected validateResolver rejection on pooled reuse")
	}
	r.poolMu.Lock()
	idleAfterDeny := len(r.idleConns)
	r.poolMu.Unlock()
	if idleAfterDeny != 0 {
		t.Fatalf("idle pool not drained on resolver denial: %d", idleAfterDeny)
	}
	report := readPolicyReport(t, counts)
	if report.Reasons["destination_host"].Total != 1 || report.Reasons["dns_upstream_failed"].Total != 0 {
		t.Fatalf("expected destination_host=1 and dns_upstream_failed=0, got %+v", report.Reasons)
	}

	// Verify bounded O(1) LRU eviction preserves hot entries at capacity.
	rCache := newRelayDNS(t.Context(), nil, new(denialCounters))
	expires := time.Now().Add(time.Minute)
	rCache.mu.Lock()
	rCache.storeLocked("hot.example.", []dns.RR{aRR("hot.example.", 60, 1)}, expires)
	for i := range maxDNSCacheEntries - 1 {
		name := fmt.Sprintf("cold-%d.example.", i)
		rCache.storeLocked(name, []dns.RR{aRR(name, 60, 2)}, expires)
	}
	if _, ok := rCache.cachedLocked("hot.example.", time.Now()); !ok {
		rCache.mu.Unlock()
		t.Fatal("hot entry missing before eviction")
	}
	rCache.storeLocked("overflow.example.", []dns.RR{aRR("overflow.example.", 60, 3)}, expires)
	cacheLen, orderLen := len(rCache.cache), rCache.cacheOrder.Len()
	_, hotKept := rCache.cache["hot.example."]
	_, coldEvicted := rCache.cache["cold-0.example."]
	rCache.mu.Unlock()
	if cacheLen != maxDNSCacheEntries || orderLen != maxDNSCacheEntries || !hotKept || coldEvicted {
		t.Fatalf("unexpected cache state: len=%d order=%d hotKept=%v coldEvicted=%v", cacheLen, orderLen, hotKept, coldEvicted)
	}

	entered, release := make(chan struct{}, 32), make(chan struct{})
	var dialCount atomic.Int32
	r2 := newRelayDNS(t.Context(), func(dialCtx context.Context, _, _ string) (net.Conn, error) {
		dialCount.Add(1)
		entered <- struct{}{}
		<-release
		return (&net.Dialer{}).DialContext(dialCtx, "tcp4", addr)
	}, new(denialCounters))
	leaderCtx, cancelLeader := context.WithCancel(t.Context())
	leaderErr := make(chan error, 1)
	go func() {
		_, _, err := r2.lookupInternalA(leaderCtx, "coalesce.example.")
		leaderErr <- err
	}()
	<-entered
	var wg sync.WaitGroup
	for range 10 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			q, rec := new(dns.Msg), new(dnsRecorder)
			q.SetQuestion("coalesce.example.", dns.TypeA)
			r2.ServeDNS(rec, q)
			if rec.message == nil || rec.message.Rcode != dns.RcodeSuccess {
				t.Errorf("coalesced query failed: %v", rec.message)
			}
		}()
	}
	cancelLeader()
	if err := <-leaderErr; !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled initiating caller did not abort promptly: %v", err)
	}
	close(release)
	wg.Wait()
	if dialCount.Load() != 1 {
		t.Fatalf("expected 1 coalesced upstream dial, got %d", dialCount.Load())
	}

	counts3 := new(denialCounters)
	rel3 := make(chan struct{})
	r3 := newRelayDNS(t.Context(), func(dialCtx context.Context, _, _ string) (net.Conn, error) {
		<-rel3
		return (&net.Dialer{}).DialContext(dialCtx, "tcp4", addr)
	}, counts3)
	for range maxDNSUpstreamSlots {
		r3.slots <- struct{}{}
	}
	for range maxDNSWaitingHandlers {
		r3.waiters <- struct{}{}
	}
	qW, recW := new(dns.Msg), new(dnsRecorder)
	qW.SetQuestion("flood.example.", dns.TypeA)
	r3.ServeDNS(recW, qW)
	if recW.message.Rcode != dns.RcodeServerFailure || readPolicyReport(t, counts3).Reasons["dns_saturated"].Total != 1 {
		t.Fatal("waiter cap not enforced")
	}
	close(rel3)
	rcode, records, err := r3.lookupInternalA(t.Context(), "internal.example.")
	if err != nil || rcode != dns.RcodeSuccess || len(records) != 1 {
		t.Fatalf("internal lookup starved by guest slots: rcode=%d err=%v", rcode, err)
	}
	for range maxDNSUpstreamSlots {
		<-r3.slots
	}
	for range maxDNSWaitingHandlers {
		<-r3.waiters
	}
}

func TestDNSDialUsesLookupDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		start := time.Now()
		var gotDeadline time.Time
		r := newRelayDNS(t.Context(), func(ctx context.Context, _, _ string) (net.Conn, error) {
			var ok bool
			gotDeadline, ok = ctx.Deadline()
			if !ok {
				t.Error("DNS dial context missing lookup deadline")
			}
			<-ctx.Done()
			return nil, ctx.Err()
		}, new(denialCounters))
		q, rec := new(dns.Msg), new(dnsRecorder)
		q.SetQuestion("hang.example.", dns.TypeA)
		r.ServeDNS(rec, q)
		if rec.message == nil || rec.message.Rcode != dns.RcodeServerFailure {
			t.Fatalf("expected SERVFAIL on timed-out dial, got %v", rec.message)
		}
		if elapsed := time.Since(start); elapsed != dnsQueryTimeout || !gotDeadline.Equal(start.Add(dnsQueryTimeout)) {
			t.Fatalf("cold dial did not use lookup deadline: elapsed=%v deadline=%v want=%v", elapsed, gotDeadline, start.Add(dnsQueryTimeout))
		}
	})

	synctest.Test(t, func(t *testing.T) {
		start := time.Now()
		var retryDeadline time.Time
		r := newRelayDNS(t.Context(), func(ctx context.Context, _, _ string) (net.Conn, error) {
			var ok bool
			retryDeadline, ok = ctx.Deadline()
			if !ok {
				t.Error("DNS retry dial context missing lookup deadline")
			}
			<-ctx.Done()
			return nil, ctx.Err()
		}, new(denialCounters))
		r.hostAddrs = func() ([]netip.Addr, error) { return nil, nil }
		client, server := net.Pipe()
		defer client.Close()
		defer server.Close()
		r.putIdleConn(client, start)
		peerDone := make(chan struct{})
		go func() {
			defer close(peerDone)
			_, _ = (&dns.Conn{Conn: server}).ReadMsg()
			time.Sleep(time.Second)
			_ = server.Close()
		}()
		q, rec := new(dns.Msg), new(dnsRecorder)
		q.SetQuestion("retry-budget.example.", dns.TypeA)
		r.ServeDNS(rec, q)
		<-peerDone
		if rec.message == nil || rec.message.Rcode != dns.RcodeServerFailure {
			t.Fatalf("expected SERVFAIL on timed-out retry dial, got %v", rec.message)
		}
		if elapsed := time.Since(start); elapsed != dnsQueryTimeout || !retryDeadline.Equal(start.Add(dnsQueryTimeout)) {
			t.Fatalf("retry dial did not preserve original lookup deadline: elapsed=%v deadline=%v want=%v", elapsed, retryDeadline, start.Add(dnsQueryTimeout))
		}
	})
}

func BenchmarkDNSCacheFullCapacity(b *testing.B) {
	r := newRelayDNS(b.Context(), nil, new(denialCounters))
	expires := time.Now().Add(time.Minute)
	answers := []dns.RR{aRR("bench.example.", 60, 1)}
	names := make([]string, maxDNSCacheEntries*2)
	for i := range names {
		names[i] = fmt.Sprintf("host-%d.example.", i)
	}
	r.mu.Lock()
	for i := range maxDNSCacheEntries {
		r.storeLocked(names[i], answers, expires)
	}
	r.mu.Unlock()
	next := maxDNSCacheEntries
	b.ResetTimer()
	for i := range b.N {
		r.mu.Lock()
		if i&1 == 0 {
			r.cachedLocked(names[(next-1)%len(names)], time.Now())
		} else {
			r.storeLocked(names[next%len(names)], answers, expires)
			next++
		}
		r.mu.Unlock()
	}
}
