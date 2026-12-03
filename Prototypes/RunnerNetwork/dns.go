package main

import (
	"container/list"
	"context"
	"encoding/binary"
	"errors"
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
	dnsQueryTimeout       = 5 * time.Second
	maxRFC2181TTL         = 0x7fffffff
)

var publicResolverAddr = netip.MustParseAddr("1.1.1.1")

type dnsCacheEntry struct {
	answers []dns.RR
	expires time.Time
	elem    *list.Element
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

// Forward DNS directly so host search domains, hosts files, VPN resolvers, and
// mDNS are never consulted. Public DNS is still an Internet egress channel.
type relayDNS struct {
	ctx            context.Context
	dial           func(context.Context, string, string) (net.Conn, error)
	counts         *denialCounters
	hostAddrs      func() ([]netip.Addr, error)
	slots, waiters chan struct{}
	client         *dns.Client
	mu             sync.Mutex
	cache          map[string]dnsCacheEntry
	cacheOrder     *list.List
	inflight       map[string]*dnsInflightCall
	poolMu         sync.Mutex
	idleConns      []pooledDNSConn
}

func newRelayDNS(ctx context.Context, dial func(context.Context, string, string) (net.Conn, error), counts *denialCounters) *relayDNS {
	r := &relayDNS{
		ctx:        ctx,
		dial:       dial,
		counts:     counts,
		hostAddrs:  hostAddresses,
		slots:      make(chan struct{}, maxDNSUpstreamSlots),
		waiters:    make(chan struct{}, maxDNSWaitingHandlers),
		client:     &dns.Client{Timeout: dnsQueryTimeout},
		cache:      make(map[string]dnsCacheEntry),
		cacheOrder: list.New(),
		inflight:   make(map[string]*dnsInflightCall),
	}
	context.AfterFunc(ctx, r.drainIdleConns)
	return r
}

func (r *relayDNS) validateResolver() error {
	err := checkHostAddress(publicResolverAddr, r.hostAddrs)
	var denied *deniedDestination
	if errors.As(err, &denied) {
		r.counts.record(denied.reason, []byte("tcp "+publicResolver))
	}
	return err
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
	if request.Opcode != dns.OpcodeQuery || len(request.Question) != 1 {
		response.Rcode = dns.RcodeRefused
		r.counts.record(dnsMalformed, []byte{byte(request.Opcode)})
		return
	}
	question := request.Question[0]
	name := strings.ToLower(question.Name)
	record := func(reason denialReason) {
		// Ignore transaction IDs and case when tracking repeated questions.
		signature := make([]byte, 0, len(name)+5)
		signature = append(signature, name...)
		signature = append(signature, 0)
		signature = binary.BigEndian.AppendUint16(signature, question.Qtype)
		signature = binary.BigEndian.AppendUint16(signature, question.Qclass)
		r.counts.record(reason, signature)
	}
	refuse := func(reason denialReason) { response.Rcode = dns.RcodeRefused; record(reason) }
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
	rcode, answers, saturated, err := r.lookupA(r.ctx, name, true)
	if saturated {
		response.Rcode = dns.RcodeServerFailure
		record(dnsSaturated)
		return
	}
	if err != nil {
		response.Rcode = dns.RcodeServerFailure
		var denied *deniedDestination
		if r.ctx.Err() == nil && !errors.As(err, &denied) {
			record(dnsUpstreamFailure)
		}
		return
	}
	response.Rcode, response.Answer = rcode, answers
}

func (r *relayDNS) cachedLocked(name string, now time.Time) ([]dns.RR, bool) {
	entry, ok := r.cache[name]
	if !ok {
		return nil, false
	}
	if !now.Before(entry.expires) {
		delete(r.cache, name)
		r.cacheOrder.Remove(entry.elem)
		return nil, false
	}
	r.cacheOrder.MoveToBack(entry.elem)
	return cloneRecordsWithTTL(entry.answers, uint32(entry.expires.Sub(now)/time.Second)), true
}

func (r *relayDNS) lookupInternalA(ctx context.Context, name string) (int, []dns.RR, error) {
	rcode, answers, _, err := r.lookupA(ctx, strings.ToLower(name), false)
	return rcode, answers, err
}

func (r *relayDNS) lookupA(ctx context.Context, name string, guest bool) (int, []dns.RR, bool, error) {
	r.mu.Lock()
	if answers, ok := r.cachedLocked(name, time.Now()); ok {
		r.mu.Unlock()
		return dns.RcodeSuccess, answers, false, nil
	}
	if err := ctx.Err(); err != nil {
		r.mu.Unlock()
		return dns.RcodeServerFailure, nil, false, err
	}
	if guest {
		// Bound total waiting guest handlers so duplicate queries for a slow name cannot accumulate unbounded goroutines.
		select {
		case r.waiters <- struct{}{}:
			defer func() { <-r.waiters }()
		default:
			r.mu.Unlock()
			return dns.RcodeServerFailure, nil, true, nil
		}
	}
	call, joining := r.inflight[name]
	if !joining {
		if guest {
			select {
			case r.slots <- struct{}{}:
			default:
				r.mu.Unlock()
				return dns.RcodeServerFailure, nil, true, nil
			}
		}
		call = &dnsInflightCall{done: make(chan struct{})}
		r.inflight[name] = call
		r.mu.Unlock()
		// Run the upstream lookup on the relay lifetime context so cancelling one coalesced caller never fails siblings.
		go r.runInflightLookup(name, call, guest)
	} else {
		r.mu.Unlock()
	}
	select {
	case <-call.done:
		if call.err != nil {
			return dns.RcodeServerFailure, nil, false, call.err
		}
		return call.rcode, call.answer, false, nil
	case <-ctx.Done():
		return dns.RcodeServerFailure, nil, false, ctx.Err()
	}
}

func (r *relayDNS) runInflightLookup(name string, call *dnsInflightCall, releaseSlot bool) {
	var answer *dns.Msg
	var err error
	defer func() {
		if releaseSlot {
			<-r.slots
		}
		r.mu.Lock()
		delete(r.inflight, name)
		if err == nil && answer != nil {
			call.rcode, call.answer = answer.Rcode, answer.Answer
			if ttl := cacheableTTL(name, answer); ttl > 0 {
				r.storeLocked(name, answer.Answer, time.Now().Add(ttl))
			}
		} else {
			call.err = err
		}
		r.mu.Unlock()
		close(call.done)
	}()
	answer, err = r.exchangePooled(r.ctx, name)
}

func (r *relayDNS) storeLocked(name string, answers []dns.RR, expires time.Time) {
	if entry, exists := r.cache[name]; exists {
		entry.answers = answers
		entry.expires = expires
		r.cacheOrder.MoveToBack(entry.elem)
		r.cache[name] = entry
		return
	}
	if len(r.cache) >= maxDNSCacheEntries {
		if oldest := r.cacheOrder.Front(); oldest != nil {
			delete(r.cache, oldest.Value.(string))
			r.cacheOrder.Remove(oldest)
		}
	}
	elem := r.cacheOrder.PushBack(name)
	r.cache[name] = dnsCacheEntry{answers: answers, expires: expires, elem: elem}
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

func cloneRecordsWithTTL(records []dns.RR, ttl uint32) []dns.RR {
	if len(records) == 0 {
		return nil
	}
	out := make([]dns.RR, len(records))
	for i, rr := range records {
		copied := dns.Copy(rr)
		copied.Header().Ttl = ttl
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
	if r.ctx.Err() != nil || len(r.idleConns) >= maxIdleDNSConns || now.Sub(createdAt) >= maxDNSConnLifetime {
		r.poolMu.Unlock()
		_ = conn.Close()
		return
	}
	r.idleConns = append(r.idleConns, pooledDNSConn{conn: conn, createdAt: createdAt, idleSince: now})
	r.poolMu.Unlock()
}

func (r *relayDNS) drainIdleConns() {
	r.poolMu.Lock()
	conns := r.idleConns
	r.idleConns = nil
	r.poolMu.Unlock()
	for _, entry := range conns {
		_ = entry.conn.Close()
	}
}

func (r *relayDNS) exchangeOnConn(lookup context.Context, connection net.Conn, name string) (*dns.Msg, bool, error) {
	query := new(dns.Msg)
	query.SetQuestion(name, dns.TypeA)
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

func isTimeoutError(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}

func (r *relayDNS) exchangePooled(ctx context.Context, name string) (*dns.Msg, error) {
	lookup, cancel := context.WithTimeout(ctx, dnsQueryTimeout)
	defer cancel()
	if conn, createdAt := r.takeIdleConn(); conn != nil {
		if err := r.validateResolver(); err != nil {
			_ = conn.Close()
			r.drainIdleConns()
			return nil, err
		}
		answer, reusable, err := r.exchangeOnConn(lookup, conn, name)
		if err == nil {
			r.finishConn(conn, createdAt, reusable)
			return answer, nil
		}
		_ = conn.Close()
		if lookup.Err() != nil || isTimeoutError(err) {
			return nil, err
		}
	}
	// TCP avoids truncated answers and uses the guest's checked dial path.
	connection, err := r.dial(lookup, "tcp", publicResolver)
	if err != nil {
		return nil, err
	}
	createdAt := time.Now()
	answer, reusable, err := r.exchangeOnConn(lookup, connection, name)
	if err != nil {
		_ = connection.Close()
		return nil, err
	}
	r.finishConn(connection, createdAt, reusable)
	return answer, nil
}
