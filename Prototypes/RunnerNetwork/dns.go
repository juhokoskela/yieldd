package main

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
)

const (
	publicResolver        = "1.1.1.1:53"
	maxDNSCacheEntries    = 2048
	maxDNSCacheAnswerRRs  = 32
	maxDNSCacheTTL        = 5 * time.Minute
	maxDNSUpstreamSlots   = 16
	maxDNSWaitingHandlers = 64
	maxIdleDNSConns       = 4
	maxIdleDNSConnAge     = 8 * time.Second
	maxDNSConnLifetime    = 60 * time.Second
	reusedDNSQueryTimeout = 2 * time.Second
	freshDNSQueryTimeout  = 5 * time.Second
	maxRFC2181TTL         = 0x7fffffff
)

var publicResolverAddr = netip.MustParseAddr("1.1.1.1")

type dnsCacheEntry struct {
	rcode   int
	answers []dns.RR
	expires time.Time
}

type dnsInflightCall struct {
	done   chan struct{}
	rcode  int
	answer []dns.RR
	err    error
}

type pooledDNSConn struct {
	conn                 net.Conn
	createdAt, idleSince time.Time
}

type relayDNS struct {
	ctx              context.Context
	dial             func(string, string) (net.Conn, error)
	counts           *denialCounters
	validateResolver func() error
	slots, waiters   chan struct{}
	client           *dns.Client
	mu               sync.Mutex
	cache            map[string]dnsCacheEntry
	inflight         map[string]*dnsInflightCall
	poolMu           sync.Mutex
	idleConns        []pooledDNSConn
	cleanupSet       bool
	closed           bool
}

func newRelayDNS(ctx context.Context, dial func(string, string) (net.Conn, error), counts *denialCounters, validateResolver func() error) *relayDNS {
	return &relayDNS{
		ctx: ctx, dial: dial, counts: counts, validateResolver: validateResolver,
		slots:    make(chan struct{}, maxDNSUpstreamSlots),
		waiters:  make(chan struct{}, maxDNSWaitingHandlers),
		client:   &dns.Client{Timeout: freshDNSQueryTimeout},
		cache:    make(map[string]dnsCacheEntry),
		inflight: make(map[string]*dnsInflightCall),
	}
}

// Forward DNS directly so host search domains, hosts files, VPN resolvers, and
// mDNS are never consulted. Public DNS is still an Internet egress channel.
func publicDNS(ctx context.Context, dial func(string, string) (net.Conn, error), counts *denialCounters) dns.Handler {
	return newRelayDNS(ctx, dial, counts, nil)
}

func (r *relayDNS) ServeDNS(w dns.ResponseWriter, request *dns.Msg) {
	response := new(dns.Msg)
	response.SetReply(request)
	response.RecursionAvailable = true
	defer func() {
		if w.LocalAddr().Network() == "udp" {
			response.Truncate(dns.MinMsgSize)
		}
		_ = w.WriteMsg(response)
	}()
	var signature []byte
	refuse := func(reason denialReason) { response.Rcode = dns.RcodeRefused; r.counts.record(reason, signature) }
	if request.Opcode != dns.OpcodeQuery || len(request.Question) != 1 {
		signature = []byte{byte(request.Opcode)}
		refuse(dnsMalformed)
		return
	}
	question := request.Question[0]
	name := strings.ToLower(question.Name)
	// Ignore transaction IDs and case when tracking repeated questions.
	signature = make([]byte, 0, len(name)+5)
	signature = append(signature, name...)
	signature = append(signature, 0)
	signature = binary.BigEndian.AppendUint16(signature, question.Qtype)
	signature = binary.BigEndian.AppendUint16(signature, question.Qclass)
	if question.Qclass != dns.ClassINET || !dns.IsFqdn(name) {
		refuse(dnsMalformed)
		return
	}
	if !strings.Contains(strings.TrimSuffix(name, "."), ".") ||
		name == "home.arpa." || strings.HasSuffix(name, ".home.arpa.") ||
		strings.HasSuffix(name, ".local.") || strings.HasSuffix(name, ".localhost.") {
		refuse(dnsLocalName)
		return
	}
	if question.Qtype != dns.TypeA && question.Qtype != dns.TypeAAAA {
		refuse(dnsRecordType)
		return
	}
	// There is no IPv6 packet path in this prototype. Answer AAAA with NODATA.
	if question.Qtype == dns.TypeAAAA {
		return
	}
	rcode, answers, saturated, err := r.lookupGuestA(r.ctx, name, question.Name)
	if saturated {
		response.Rcode = dns.RcodeServerFailure
		r.counts.record(dnsSaturated, signature)
		return
	}
	if err != nil {
		response.Rcode = dns.RcodeServerFailure
		var denied *deniedDestination
		if r.ctx.Err() == nil && !errors.As(err, &denied) {
			r.counts.record(dnsUpstreamFailure, signature)
		}
		return
	}
	response.Rcode, response.Answer = rcode, answers
}

func (r *relayDNS) cachedLocked(normalizedName string, now time.Time) (int, []dns.RR, bool) {
	entry, ok := r.cache[normalizedName]
	if !ok {
		return 0, nil, false
	}
	if !now.Before(entry.expires) {
		delete(r.cache, normalizedName)
		return 0, nil, false
	}
	rem := max(int64(entry.expires.Sub(now)/time.Second), 0)
	return entry.rcode, cloneRecords(entry.answers, rem), true
}

func (r *relayDNS) lookupCache(normalizedName string) (int, []dns.RR, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.cachedLocked(normalizedName, time.Now())
}

func (r *relayDNS) lookupGuestA(ctx context.Context, normalizedName, wireName string) (int, []dns.RR, bool, error) {
	if rcode, answers, ok := r.lookupCache(normalizedName); ok {
		return rcode, answers, false, nil
	}
	// Bound total waiting guest handlers so duplicate queries for a slow name cannot accumulate unbounded goroutines.
	select {
	case r.waiters <- struct{}{}:
		defer func() { <-r.waiters }()
	default:
		return dns.RcodeServerFailure, nil, true, nil
	}
	return r.lookupSharedA(ctx, normalizedName, wireName, true)
}

func (r *relayDNS) lookupInternalA(ctx context.Context, name string) (int, []dns.RR, error) {
	normalized := strings.ToLower(name)
	if rcode, answers, ok := r.lookupCache(normalized); ok {
		return rcode, answers, nil
	}
	rcode, answers, _, err := r.lookupSharedA(ctx, normalized, name, false)
	return rcode, answers, err
}

func (r *relayDNS) lookupSharedA(ctx context.Context, normalizedName, wireName string, enforceGuestSlots bool) (int, []dns.RR, bool, error) {
	r.mu.Lock()
	if rcode, answers, ok := r.cachedLocked(normalizedName, time.Now()); ok {
		r.mu.Unlock()
		return rcode, answers, false, nil
	}
	call, joining := r.inflight[normalizedName]
	if !joining {
		if enforceGuestSlots {
			select {
			case r.slots <- struct{}{}:
			default:
				r.mu.Unlock()
				return dns.RcodeServerFailure, nil, true, nil
			}
		}
		call = &dnsInflightCall{done: make(chan struct{})}
		r.inflight[normalizedName] = call
		r.mu.Unlock()
		// Run the upstream lookup on the relay lifetime context so cancelling one coalesced caller never fails siblings.
		go r.runInflightLookup(normalizedName, wireName, call, enforceGuestSlots)
	} else {
		r.mu.Unlock()
	}
	select {
	case <-call.done:
		if call.err != nil {
			return dns.RcodeServerFailure, nil, false, call.err
		}
		return call.rcode, cloneRecords(call.answer, -1), false, nil
	case <-ctx.Done():
		return dns.RcodeServerFailure, nil, false, ctx.Err()
	}
}

func (r *relayDNS) runInflightLookup(normalizedName, wireName string, call *dnsInflightCall, releaseSlot bool) {
	var answer *dns.Msg
	var err error
	defer func() {
		if recovered := recover(); recovered != nil {
			answer, err = nil, fmt.Errorf("DNS lookup panic: %v", recovered)
		}
		if releaseSlot {
			<-r.slots
		}
		r.mu.Lock()
		delete(r.inflight, normalizedName)
		switch {
		case err == nil && answer != nil:
			call.rcode, call.answer = answer.Rcode, answer.Answer
			if ttl := cacheableTTL(normalizedName, answer); ttl > 0 {
				r.storeLocked(normalizedName, answer.Rcode, answer.Answer, time.Now().Add(ttl))
			}
		case err != nil:
			call.err = err
		default:
			call.err = errors.New("DNS lookup aborted")
		}
		r.mu.Unlock()
		close(call.done)
	}()
	answer, err = r.exchangePooled(r.ctx, wireName)
}

func (r *relayDNS) storeLocked(name string, rcode int, answers []dns.RR, expires time.Time) {
	if _, exists := r.cache[name]; !exists && len(r.cache) >= maxDNSCacheEntries {
		now := time.Now()
		for k, v := range r.cache {
			if !now.Before(v.expires) {
				delete(r.cache, k)
			}
		}
		if len(r.cache) >= maxDNSCacheEntries {
			var oldestKey string
			var oldestExpiry time.Time
			for k, v := range r.cache {
				if oldestKey == "" || v.expires.Before(oldestExpiry) {
					oldestKey, oldestExpiry = k, v.expires
				}
			}
			delete(r.cache, oldestKey)
		}
	}
	r.cache[name] = dnsCacheEntry{rcode: rcode, answers: cloneRecords(answers, -1), expires: expires}
}

func cacheableTTL(normalizedName string, answer *dns.Msg) time.Duration {
	if answer == nil || answer.Rcode != dns.RcodeSuccess || answer.Truncated ||
		len(answer.Answer) == 0 || len(answer.Answer) > maxDNSCacheAnswerRRs {
		return 0
	}
	var cnames map[string]string
	var minTTL uint32
	for i, rr := range answer.Answer {
		hdr := rr.Header()
		// RFC 2181 §8: TTL values with the most significant bit set must be treated as 0.
		if hdr.Ttl == 0 || hdr.Ttl > maxRFC2181TTL {
			return 0
		}
		if i == 0 || hdr.Ttl < minTTL {
			minTTL = hdr.Ttl
		}
		if cname, ok := rr.(*dns.CNAME); ok && hdr.Class == dns.ClassINET {
			if cnames == nil {
				cnames = make(map[string]string, 4)
			}
			cnames[strings.ToLower(hdr.Name)] = strings.ToLower(cname.Target)
		}
	}
	target := normalizedName
	for range len(cnames) {
		next, ok := cnames[target]
		if !ok {
			break
		}
		target = next
	}
	if _, cyclic := cnames[target]; cyclic {
		return 0
	}
	for _, rr := range answer.Answer {
		if a, ok := rr.(*dns.A); ok && a.Hdr.Class == dns.ClassINET && strings.ToLower(a.Hdr.Name) == target {
			return min(time.Duration(minTTL)*time.Second, maxDNSCacheTTL)
		}
	}
	return 0
}

// cloneRecords copies records; if ttl >= 0, each copied record's TTL is overwritten with uint32(ttl).
func cloneRecords(records []dns.RR, ttl int64) []dns.RR {
	if len(records) == 0 {
		return nil
	}
	out := make([]dns.RR, len(records))
	for i, rr := range records {
		copied := dns.Copy(rr)
		if ttl >= 0 {
			copied.Header().Ttl = uint32(ttl)
		}
		out[i] = copied
	}
	return out
}

func (r *relayDNS) takeIdleConn() (net.Conn, time.Time) {
	r.poolMu.Lock()
	defer r.poolMu.Unlock()
	now := time.Now()
	for len(r.idleConns) > 0 {
		last := r.idleConns[len(r.idleConns)-1]
		r.idleConns = r.idleConns[:len(r.idleConns)-1]
		if now.Sub(last.idleSince) < maxIdleDNSConnAge && now.Sub(last.createdAt) < maxDNSConnLifetime {
			return last.conn, last.createdAt
		}
		_ = last.conn.Close()
	}
	return nil, time.Time{}
}

func (r *relayDNS) putIdleConn(conn net.Conn, createdAt time.Time) {
	now := time.Now()
	r.poolMu.Lock()
	if r.closed || r.ctx.Err() != nil || len(r.idleConns) >= maxIdleDNSConns || now.Sub(createdAt) >= maxDNSConnLifetime {
		r.poolMu.Unlock()
		_ = conn.Close()
		return
	}
	if !r.cleanupSet {
		r.cleanupSet = true
		context.AfterFunc(r.ctx, func() { r.drainIdleConns(true) })
	}
	r.idleConns = append(r.idleConns, pooledDNSConn{conn: conn, createdAt: createdAt, idleSince: now})
	r.poolMu.Unlock()
}

func (r *relayDNS) drainIdleConns(closePool bool) {
	r.poolMu.Lock()
	if closePool {
		r.closed = true
	}
	conns := r.idleConns
	r.idleConns = nil
	r.poolMu.Unlock()
	for _, entry := range conns {
		_ = entry.conn.Close()
	}
}

func (r *relayDNS) exchangeOnConn(ctx context.Context, connection net.Conn, name string, timeout time.Duration) (*dns.Msg, bool, error) {
	query := new(dns.Msg)
	query.SetQuestion(name, dns.TypeA)
	lookup, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	stop := context.AfterFunc(lookup, func() { _ = connection.Close() })
	answer, _, err := r.client.ExchangeWithConnContext(lookup, query, &dns.Conn{Conn: connection})
	stopped := stop()
	reusable := err == nil && stopped && connection.SetDeadline(time.Time{}) == nil
	return answer, reusable, err
}

func (r *relayDNS) finishConn(conn net.Conn, createdAt time.Time, reusable bool) {
	if reusable {
		r.putIdleConn(conn, createdAt)
	} else {
		_ = conn.Close()
	}
}

func (r *relayDNS) exchangePooled(ctx context.Context, name string) (*dns.Msg, error) {
	if conn, createdAt := r.takeIdleConn(); conn != nil {
		if r.validateResolver != nil {
			if err := r.validateResolver(); err != nil {
				_ = conn.Close()
				r.drainIdleConns(false)
				return nil, err
			}
		}
		answer, reusable, err := r.exchangeOnConn(ctx, conn, name, reusedDNSQueryTimeout)
		if err == nil {
			r.finishConn(conn, createdAt, reusable)
			return answer, nil
		}
		_ = conn.Close()
		if ctx.Err() != nil {
			return nil, err
		}
	}
	// TCP avoids truncated answers and uses the guest's checked dial path.
	connection, err := r.dial("tcp", publicResolver)
	if err != nil {
		return nil, err
	}
	createdAt := time.Now()
	answer, reusable, err := r.exchangeOnConn(ctx, connection, name, freshDNSQueryTimeout)
	if err != nil {
		_ = connection.Close()
		return nil, err
	}
	r.finishConn(connection, createdAt, reusable)
	return answer, nil
}
