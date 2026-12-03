package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"slices"
	"time"

	"github.com/actions/scaleset"
)

const cleanupRetryDelay = 5 * time.Second

type coordinatorCall struct {
	placement bool
	ctx       context.Context
	run       func(context.Context) error
	result    chan error
}

type coordinatorLoop struct {
	worker          *coordinator
	ctx             context.Context
	calls           chan coordinatorCall
	jobEvents       chan coordinatorCall
	renewals        chan coordinatorCall
	capacityChanged chan struct{}
	demandObserved  bool
	desiredCount    int
}

func newCoordinatorLoop(ctx context.Context, worker *coordinator) *coordinatorLoop {
	return &coordinatorLoop{worker: worker, ctx: ctx, calls: make(chan coordinatorCall), jobEvents: make(chan coordinatorCall), renewals: make(chan coordinatorCall), capacityChanged: make(chan struct{}, 1)}
}

func earliestDeadline(a, b time.Time) time.Time {
	if a.IsZero() || (!b.IsZero() && b.Before(a)) {
		return b
	}
	return a
}

func (s *coordinatorLoop) run() error {
	timer := time.NewTimer(0)
	timer.Stop()
	defer timer.Stop()
	var retryAt time.Time
	observedStartupExpiry := make(map[string]time.Time)
	for {
		var expired <-chan time.Time
		deadline := s.worker.demandRetryAt
		var startupDeadline, fenceDeadline time.Time
		for _, when := range s.worker.fenceRetryAt {
			fenceDeadline = earliestDeadline(fenceDeadline, when)
		}
		deadline = earliestDeadline(deadline, fenceDeadline)
		retryPending := false
		protectDevices := s.protectColdDevices()
		if !protectDevices && s.worker.verificationPaused() {
			deadline = earliestDeadline(deadline, s.worker.verificationRetryAt)
		}
		deadline = earliestDeadline(deadline, s.worker.hostedRetryAt())
		observeStartup := s.demandObserved && s.desiredCount > 0 && s.worker.paused == nil && !s.worker.demandUnavailable
		for name := range observedStartupExpiry {
			if l := s.worker.state.Leases[name]; l == nil || !l.Local.awaitingStart() {
				delete(observedStartupExpiry, name)
			}
		}
		for _, l := range s.worker.state.Leases {
			if protectDevices && l.Local == nil {
				continue
			}
			if l.CleanupIntent {
				if when := s.worker.cleanupRetry[l.Name].until; when.IsZero() {
					retryPending = true
				} else {
					deadline = earliestDeadline(deadline, when)
				}
				continue
			}
			if l.Local == nil {
				continue
			}
			if local := l.Local; observeStartup && local.awaitingStart() && s.worker.fenceRetryAt[l.Name].IsZero() && !local.Expires.Equal(observedStartupExpiry[l.Name]) {
				when := local.Expires
				if local.expired() {
					when = time.Now()
				}
				startupDeadline = earliestDeadline(startupDeadline, when)
			}
			if l.Name == s.worker.fenceBlockedOffer && !fenceDeadline.IsZero() {
				continue
			}
			if l.Local.Phase == localAccepted || (s.worker.demandRetryAt.IsZero() && (l.Local.Phase == localDeclined || (s.demandObserved && l.Local.Phase == localOffered))) {
				when := l.Local.Expires
				if l.Local.expired() {
					when = time.Now()
				}
				deadline = earliestDeadline(deadline, when)
			}
		}
		deadline = earliestDeadline(deadline, startupDeadline)
		if retryPending {
			if retryAt.IsZero() {
				retryAt = time.Now().Add(cleanupRetryDelay)
			}
			deadline = earliestDeadline(deadline, retryAt)
		} else {
			retryAt = time.Time{}
		}
		if !deadline.IsZero() {
			timer.Reset(time.Until(deadline))
			expired = timer.C
		}

		var err error
		select {
		case <-s.ctx.Done():
			return nil
		case <-s.capacityChanged:
			if s.demandObserved {
				err = s.redrive()
			}
		case <-expired:
			if !startupDeadline.IsZero() && !time.Now().Before(startupDeadline) {
				var expiredNames []string
				for name, l := range s.worker.state.Leases {
					if l.Local.awaitingStart() && l.Local.expired() {
						expiredNames = append(expiredNames, name)
					}
				}
				slices.Sort(expiredNames)
				if err := s.worker.retractExpiredLocals(expiredNames); err != nil {
					return err
				}
				for _, name := range expiredNames {
					observedStartupExpiry[name] = expiredSentinel
				}
				s.worker.refreshDemand = true
			}
			retryAt = time.Time{}
			err = s.redrive()
		case call := <-s.jobEvents:
			err = s.runCall(call)
		case call := <-s.renewals:
			err = s.runRenewal(call)
		case call := <-s.calls:
			err = s.runOrdinaryCall(call)
		}
		timer.Stop()
		if err != nil {
			return err
		}
	}
}

func (s *coordinatorLoop) runOrdinaryCall(call coordinatorCall) error {
	if call.placement && call.ctx.Err() == nil && s.ctx.Err() == nil {
		if err := s.yieldToLeaseEvents(); err != nil {
			call.result <- err
			return err
		}
	}
	return s.runCall(call)
}

func (s *coordinatorLoop) runCall(call coordinatorCall) error {
	ctx, cancel := context.WithTimeout(call.ctx, 60*time.Second)
	// The upstream listener detaches callback cancellation; restore shutdown here.
	stop := context.AfterFunc(s.ctx, cancel)
	err := s.ctx.Err()
	if err == nil {
		err = ctx.Err()
	}
	if err == nil {
		err = call.run(ctx)
	}
	stop()
	cancel()
	call.result <- err
	if isJournalWrite(err) {
		return err
	}
	return nil
}

func (s *coordinatorLoop) protectColdDevices() bool {
	return !s.demandObserved && s.worker.demandUnavailable && s.worker.hasActiveLocal()
}

func (s *coordinatorLoop) yieldToLeaseEvents() error {
	// Renewals and job events have separate budgets so a renewal burst cannot hide a start that the next fence must see.
	for range maximumAssignments {
		select {
		case call := <-s.renewals:
			if err := s.runRenewal(call); err != nil {
				return err
			}
		default:
			return s.runPendingJobEvents()
		}
	}
	return s.runPendingJobEvents()
}

func (s *coordinatorLoop) runRenewal(call coordinatorCall) error {
	if err := s.runPendingJobEvents(); err != nil {
		call.result <- err
		return err
	}
	return s.runCall(call)
}

func (s *coordinatorLoop) runPendingJobEvents() error {
	for range maximumAssignments {
		select {
		case call := <-s.jobEvents:
			if err := s.runCall(call); err != nil {
				return err
			}
		default:
			return nil
		}
	}
	return nil
}

func (s *coordinatorLoop) redrive() error {
	if err := s.yieldToLeaseEvents(); err != nil {
		return err
	}
	if s.ctx.Err() != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(s.ctx, 60*time.Second)
	defer cancel()
	for name, when := range s.worker.fenceRetryAt {
		if !time.Now().Before(when) {
			delete(s.worker.fenceRetryAt, name)
			s.worker.refreshDemand = true
		}
	}
	if s.protectColdDevices() {
		s.worker.expireHostedBackoff()
		for _, name := range s.worker.names() {
			a := s.worker.assigned(name)
			l := a.lease
			if l.Local == nil || !(l.CleanupIntent || ((l.Local.Phase == localAccepted || l.Local.Phase == localDeclined) && l.Local.expired())) {
				continue
			}
			if l.CleanupIntent && time.Now().Before(s.worker.cleanupRetry[name].until) {
				continue
			}
			if _, err := a.reconcile(ctx, true); err != nil {
				if isJournalWrite(err) || onlyCancellation(err) {
					return err
				}
				s.worker.scheduleRetryAfterLocalCleanup(ctx, name, err)
				s.worker.logger.Warn("Local cleanup retained during session setup", "runner", name, "error", err)
			}
			if ctx.Err() != nil {
				return s.ctx.Err()
			}
		}
		return nil
	}
	_, err := s.worker.HandleDesiredRunnerCount(ctx, s.desiredCount)
	return err
}

func (s *coordinatorLoop) invoke(ctx context.Context, run func(context.Context) error) error {
	return s.enqueue(s.calls, coordinatorCall{ctx: ctx, run: run})
}

func (s *coordinatorLoop) invokeRenewal(ctx context.Context, run func(context.Context) error) error {
	return s.enqueue(s.renewals, coordinatorCall{ctx: ctx, run: run})
}

func (s *coordinatorLoop) enqueue(calls chan<- coordinatorCall, call coordinatorCall) error {
	call.result = make(chan error, 1)
	select {
	case <-call.ctx.Done():
		return call.ctx.Err()
	case <-s.ctx.Done():
		return s.ctx.Err()
	case calls <- call:
	}
	return <-call.result
}

func (s *coordinatorLoop) enqueueCallback(calls chan<- coordinatorCall, call coordinatorCall) error {
	if err := s.enqueue(calls, call); err != nil {
		return &callbackError{err}
	}
	return nil
}

func (s *coordinatorLoop) HandleDesiredRunnerCount(ctx context.Context, count int) (int, error) {
	var actual int
	err := s.enqueueCallback(s.calls, coordinatorCall{ctx: ctx, placement: true, run: func(ctx context.Context) (err error) {
		s.demandObserved, s.desiredCount, s.worker.demandUnavailable = true, count, false
		actual, err = s.worker.HandleDesiredRunnerCount(ctx, count)
		return err
	}})
	return actual, err
}

func (s *coordinatorLoop) suspendProvisioning() error {
	return s.invoke(s.ctx, func(context.Context) error {
		s.worker.demandUnavailable = true
		s.worker.device.forget(s.worker.state.Owner)
		return nil
	})
}

func (s *coordinatorLoop) HandleJobStarted(ctx context.Context, job *scaleset.JobStarted) error {
	return s.enqueueCallback(s.jobEvents, coordinatorCall{ctx: ctx, run: func(ctx context.Context) error { return s.worker.HandleJobStarted(ctx, job) }})
}

func (s *coordinatorLoop) HandleJobCompleted(ctx context.Context, job *scaleset.JobCompleted) error {
	return s.enqueueCallback(s.jobEvents, coordinatorCall{ctx: ctx, run: func(ctx context.Context) error { return s.worker.HandleJobCompleted(ctx, job) }})
}

func listenForDevice(address, token string, allowNonLoopback bool) (net.Listener, error) {
	host, _, err := net.SplitHostPort(address)
	ip := net.ParseIP(host)
	if err != nil || ip == nil || (!ip.IsLoopback() && !ip.IsUnspecified()) {
		return nil, errors.New("client-listen must use a loopback or unspecified IP address")
	}
	if !ip.IsLoopback() && !allowNonLoopback {
		return nil, errors.New("non-loopback device HTTP requires --allow-non-loopback-client-listen; use it only inside a container with a loopback-only published port and an HTTPS proxy")
	}
	if len(token) < 32 || len(token) > 256 {
		return nil, errors.New("YIELDD_CLIENT_TOKEN must contain 32 to 256 non-whitespace characters")
	}
	for _, c := range []byte(token) {
		if c < 33 || c > 126 {
			return nil, errors.New("YIELDD_CLIENT_TOKEN must contain printable ASCII characters")
		}
	}
	return net.Listen("tcp", address)
}

func (d *deviceRouter) deviceHandler(token string) http.Handler {
	expected := sha256.Sum256([]byte("Bearer " + token))
	var pollSlots [maximumAssignments]chan struct{}
	for i := range pollSlots {
		pollSlots[i] = make(chan struct{}, 1)
	}
	type route struct {
		renewal bool
		handle  func(context.Context, *coordinator, deviceRequest) (any, error)
	}
	routes := map[string]route{
		"/v1/accept": {handle: func(ctx context.Context, c *coordinator, r deviceRequest) (any, error) { return c.acceptDevice(ctx, r) }},
		"/v1/complete": {handle: func(ctx context.Context, c *coordinator, r deviceRequest) (any, error) {
			return struct{}{}, c.completeDevice(ctx, r)
		}},
		"/v1/decline": {handle: func(_ context.Context, c *coordinator, r deviceRequest) (any, error) {
			return struct{}{}, c.declineDevice(r)
		}},
		"/v1/renew": {renewal: true, handle: func(ctx context.Context, c *coordinator, r deviceRequest) (any, error) { return c.renewDevice(ctx, r) }},
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		provided := sha256.Sum256([]byte(r.Header.Get("Authorization")))
		if subtle.ConstantTimeCompare(expected[:], provided[:]) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", http.MethodPost)
			http.Error(w, "POST required", http.StatusMethodNotAllowed)
			return
		}
		rt, knownRoute := routes[r.URL.Path]
		if r.URL.Path != "/v1/poll" && !knownRoute {
			http.NotFound(w, r)
			return
		}
		var req deviceRequest
		if _, err := decodeStrictJSON(http.MaxBytesReader(w, r.Body, 4096), &req); err != nil {
			http.Error(w, "invalid request", http.StatusBadRequest)
			return
		}
		if req.Slot < 0 || req.Slot >= maximumAssignments {
			http.Error(w, "invalid worker slot", http.StatusBadRequest)
			return
		}
		var response any
		var err error
		if r.URL.Path == "/v1/poll" {
			select {
			case pollSlots[req.Slot] <- struct{}{}:
				defer func() { <-pollSlots[req.Slot] }()
			default:
				http.Error(w, "one poll per worker slot", http.StatusConflict)
				return
			}
			var offer *deviceOffer
			offer, err = d.poll(r.Context(), req)
			if err == nil && offer == nil {
				w.WriteHeader(http.StatusNoContent)
				return
			}
			response = offer
		} else {
			err = d.invokeCall(r.Context(), req, rt.renewal, func(ctx context.Context, worker *coordinator) (callErr error) {
				response, callErr = rt.handle(ctx, worker, req)
				return callErr
			})
		}
		if err != nil && r.URL.Path == "/v1/complete" && r.Context().Err() == nil {
			if worker := d.drainedWorker(req.Owner); worker != nil {
				response, err = rt.handle(r.Context(), worker, req)
			}
		}
		if err != nil {
			if onlyCancellation(err) {
				http.Error(w, "coordinator is stopping; retry with the same recovery state", http.StatusServiceUnavailable)
				return
			}
			var rejection *deviceError
			if errors.As(err, &rejection) {
				http.Error(w, rejection.message, rejection.status)
			} else {
				http.Error(w, "coordinator operation failed; retain local recovery state", http.StatusServiceUnavailable)
			}
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(response)
	})
}
