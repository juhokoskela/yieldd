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
			t.Errorf("unexpected DNS destination: %s %s", network, address)
		}
		return permittedDial(t.Context(), network, address, func() ([]netip.Addr, error) { return nil, nil },
			func(_ context.Context, network, address string) (net.Conn, error) {
				if network != "tcp4" || address != publicResolver {
					t.Errorf("DNS bypassed numeric validation: %s %s", network, address)
				}
				client, server := net.Pipe()
				done := make(chan struct{})
				t.Cleanup(func() { client.Close(); server.Close(); <-done })
				go func() {
					defer close(done)
					defer server.Close()
					server.SetDeadline(time.Now().Add(3 * time.Second))
					wire := &dns.Conn{Conn: server}
					q, err := wire.ReadMsg()
					if err != nil {
						t.Error(err)
						return
					}
					queries <- q.Question[0]
					ans := new(dns.Msg)
					ans.SetReply(q)
					ans.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: q.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET}, A: net.IPv4(8, 8, 8, 8)}}
					if err := wire.WriteMsg(ans); err != nil {
						t.Error(err)
					}
				}()
				return client, nil
			})
	})
	for _, tr := range []string{"udp", "tcp"} {
		var conn net.Conn
		var err error
		if tr == "udp" {
			conn, err = gonet.DialUDP(s, nil, &tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{192, 168, 127, 1}), Port: 53}, ipv4.ProtocolNumber)
		} else {
			conn, err = guestDial(t.Context(), s, gatewayIP+":53")
		}
		noErr(t, err)
		q := new(dns.Msg)
		q.SetQuestion("public.example.", dns.TypeA)
		ans, _, err := (&dns.Client{Timeout: 3 * time.Second}).ExchangeWithConnContext(t.Context(), q, &dns.Conn{Conn: conn})
		conn.Close()
		req(t, err == nil && ans != nil && len(ans.Answer) == 1, tr, ans, err)
		select {
		case got := <-queries:
			req(t, got == q.Question[0], "upstream question changed:", got)
		case <-time.After(time.Second):
			t.Fatal("guest DNS did not cross checked dial")
		}
	}
	conn, err := guestDial(t.Context(), s, gatewayIP+":53")
	noErr(t, err)
	defer conn.Close()
	q := new(dns.Msg)
	q.SetQuestion("private.local.", dns.TypeTXT)
	ans, _, err := (&dns.Client{Timeout: 3 * time.Second}).ExchangeWithConnContext(t.Context(), q, &dns.Conn{Conn: conn})
	req(t, err == nil && ans != nil && ans.Rcode == dns.RcodeRefused, ans, err)
	select {
	case got := <-queries:
		t.Fatalf("rejected query reached upstream: %v", got)
	default:
	}
}

func TestDNSRejectsLocalNamesUnneededTypesAndHostResolver(t *testing.T) {
	counts := new(denialCounters)
	h := newRelayDNS(t.Context(), func(context.Context, string, string) (net.Conn, error) {
		t.Error("rejected DNS dialed")
		return nil, errDenied
	}, counts)
	for _, tc := range []struct {
		name string
		kind uint16
	}{
		{"printer.local.", dns.TypeA}, {"host.LOCAL.", dns.TypeA}, {"printer.", dns.TypeA},
		{"service.localhost.", dns.TypeA}, {"home.arpa.", dns.TypeA}, {"host.home.arpa.", dns.TypeA},
		{"public.example.", dns.TypeTXT}, {"public.example.", dns.TypeCNAME}, {"public.example.", dns.TypeMX},
		{"public.example.", dns.TypeNS}, {"public.example.", dns.TypeSRV}, {"public.example.", dns.TypeANY},
	} {
		q, resp := new(dns.Msg), new(dnsRecorder)
		q.SetQuestion(tc.name, tc.kind)
		h.ServeDNS(resp, q)
		req(t, resp.message != nil && resp.message.Rcode == dns.RcodeRefused, tc.name, tc.kind, resp.message)
	}
	rep := readPolicyReport(t, counts)
	req(t, rep.Reasons["dns_malformed"].Total+rep.Reasons["dns_local_name"].Total+rep.Reasons["dns_record_type"].Total == 12, rep)

	q4, r4 := new(dns.Msg), new(dnsRecorder)
	q4.SetQuestion("public.example.", dns.TypeAAAA)
	h.ServeDNS(r4, q4)
	req(t, r4.message != nil && r4.message.Rcode == dns.RcodeSuccess && len(r4.message.Answer) == 0, "expected AAAA NODATA")

	h2 := newRelayDNS(t.Context(), func(ctx context.Context, network, address string) (net.Conn, error) {
		return permittedDial(ctx, network, address,
			func() ([]netip.Addr, error) { return []netip.Addr{netip.MustParseAddr("1.1.1.1")}, nil },
			func(context.Context, string, string) (net.Conn, error) { t.Error("dialed host"); return nil, errDenied })
	}, new(denialCounters))
	q5, r5 := new(dns.Msg), new(dnsRecorder)
	q5.SetQuestion("public.example.", dns.TypeA)
	h2.ServeDNS(r5, q5)
	req(t, r5.message != nil && r5.message.Rcode == dns.RcodeServerFailure, "resolver policy failure not returned")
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
	noErr(t, err)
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
	// 1. Cacheability edge cases: CNAME chains, cycles, 32-RR cap, RFC 2181 high-bit TTL, truncated, NODATA.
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
		req(t, cacheableTTL("a.example.", tc.ans) == tc.want, tc.name, cacheableTTL("a.example.", tc.ans), tc.want)
	}

	// 2. Cache hit, TCP connection reuse across names, deterministic closed-peer retry, and live resolver revalidation.
	var dropOnce atomic.Bool
	addr, conns, queries := serveMockDNS(t, func(q *dns.Msg) *dns.Msg {
		if q.Question[0].Name == "slow.example." {
			time.Sleep(2200 * time.Millisecond)
		}
		if q.Question[0].Name == "drop.example." && dropOnce.CompareAndSwap(true, false) {
			return nil // close pooled peer to force fresh dial retry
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
	req(t, ask("one.example.").Rcode == dns.RcodeSuccess && ask("ONE.EXAMPLE.").Rcode == dns.RcodeSuccess, "cache hit failed")
	req(t, queries.Load() == 1 && conns.Load() == 1, "expected 1 cached query on 1 conn:", queries.Load(), conns.Load())
	req(t, ask("two.example.").Rcode == dns.RcodeSuccess && conns.Load() == 1 && queries.Load() == 2, "expected pooled TCP reuse:", conns.Load(), queries.Load())
	req(t, ask("slow.example.").Rcode == dns.RcodeSuccess && conns.Load() == 1 && queries.Load() == 3, "expected >2s response on reused pooled conn without retry:", conns.Load(), queries.Load())
	dropOnce.Store(true)
	req(t, ask("drop.example.").Rcode == dns.RcodeSuccess && conns.Load() == 2, "expected fresh dial retry after closed peer:", conns.Load())
	denyResolver.Store(true)
	req(t, ask("blocked.example.").Rcode == dns.RcodeServerFailure, "expected validateResolver rejection on pooled reuse")
	r.poolMu.Lock()
	idleAfterDeny := len(r.idleConns)
	r.poolMu.Unlock()
	req(t, idleAfterDeny == 0, "idle pool not drained on resolver denial:", idleAfterDeny)
	report := readPolicyReport(t, counts)
	req(t, report.Reasons["destination_host"].Total == 1 && report.Reasons["dns_upstream_failed"].Total == 0, report.Reasons)

	// Verify bounded O(1) LRU eviction preserves hot entries at capacity.
	rCache := newRelayDNS(t.Context(), nil, new(denialCounters))
	expires := time.Now().Add(time.Minute)
	rCache.mu.Lock()
	rCache.storeLocked("hot.example.", []dns.RR{aRR("hot.example.", 60, 1)}, expires)
	for i := range maxDNSCacheEntries - 1 {
		name := fmt.Sprintf("cold-%d.example.", i)
		rCache.storeLocked(name, []dns.RR{aRR(name, 60, 2)}, expires)
	}
	_, hotBefore := rCache.cachedLocked("hot.example.", time.Now())
	rCache.storeLocked("overflow.example.", []dns.RR{aRR("overflow.example.", 60, 3)}, expires)
	cacheLen, orderLen := len(rCache.cache), rCache.cacheOrder.Len()
	_, hotKept := rCache.cache["hot.example."]
	_, coldEvicted := rCache.cache["cold-0.example."]
	rCache.mu.Unlock()
	req(t, hotBefore && cacheLen == maxDNSCacheEntries && orderLen == maxDNSCacheEntries && hotKept && !coldEvicted, cacheLen, orderLen, hotKept, coldEvicted)

	// 3. Singleflight coalescing, leader cancellation isolation (initiating caller cancels while follower still succeeds), and 64-waiter cap.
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
	req(t, errors.Is(<-leaderErr, context.Canceled), "cancelled initiating caller did not abort promptly")
	close(release)
	wg.Wait()
	req(t, dialCount.Load() == 1, "expected 1 coalesced upstream dial, got:", dialCount.Load())

	// Waiter cap bounds duplicate floods (>64) while internal lookup bypasses guest slots.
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
	req(t, recW.message.Rcode == dns.RcodeServerFailure && readPolicyReport(t, counts3).Reasons["dns_saturated"].Total == 1, "waiter cap not enforced")
	close(rel3)
	rcode, records, err := r3.lookupInternalA(t.Context(), "internal.example.")
	req(t, err == nil && rcode == dns.RcodeSuccess && len(records) == 1, "internal lookup starved by guest slots:", rcode, err)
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
