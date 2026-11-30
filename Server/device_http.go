package main

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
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

// One event loop owns all coordinator state, including writes that span remote API calls.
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

// earliestDeadline ignores unset (zero) deadlines.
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

		select {
		case <-s.ctx.Done():
			return nil
		case <-s.capacityChanged:
			if s.demandObserved {
				if err := s.redrive(); err != nil {
					return err
				}
			}
		case <-expired:
			if !startupDeadline.IsZero() && !time.Now().Before(startupDeadline) {
				now := time.Now()
				var expiredNames []string
				for name, l := range s.worker.state.Leases {
					if l.Local.awaitingStart() && (l.Local.expired() || !l.Local.Expires.After(now)) {
						expiredNames = append(expiredNames, name)
					}
				}
				slices.Sort(expiredNames)
				for _, name := range expiredNames {
					l := s.worker.state.Leases[name]
					if l == nil || l.Local == nil {
						continue
					}
					if !l.Local.Expires.Equal(expiredSentinel) {
						if s.worker.observedExpired == nil {
							s.worker.observedExpired = make(map[string]time.Time)
						}
						s.worker.observedExpired[name] = l.Local.Expires
						next := *l.Local
						next.Expires = expiredSentinel
						if err := s.worker.assigned(name).saveLocal(&next); err != nil {
							return err
						}
						delete(s.worker.observedExpired, name)
					}
					observedStartupExpiry[name] = expiredSentinel
				}
				s.worker.refreshDemand = true
			}
			retryAt = time.Time{}
			if err := s.redrive(); err != nil {
				return err
			}
		case call := <-s.jobEvents:
			if err := s.runCall(call); err != nil {
				return err
			}
		case call := <-s.renewals:
			if err := s.runRenewal(call); err != nil {
				return err
			}
		case call := <-s.calls:
			if err := s.runOrdinaryCall(call); err != nil {
				return err
			}
		}
		timer.Stop()
	}
}

func (s *coordinatorLoop) runOrdinaryCall(call coordinatorCall) error {
	// Lease events run on their own budgets before the listener callback starts its turn.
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
	// Renewals and job events have separate budgets so a full batch of renewals
	// cannot hide a start that the next fence needs to see.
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
	// Once accepted, wait for the owner to finish before the caller can read its result values.
	return <-call.result
}

func (s *coordinatorLoop) HandleDesiredRunnerCount(ctx context.Context, count int) (int, error) {
	var actual int
	run := func(ctx context.Context) (err error) {
		s.demandObserved = true
		s.desiredCount = count
		s.worker.demandUnavailable = false
		actual, err = s.worker.HandleDesiredRunnerCount(ctx, count)
		return err
	}
	err := s.enqueue(s.calls, coordinatorCall{ctx: ctx, run: run, placement: true})
	if err != nil {
		return actual, &callbackError{err}
	}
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
	err := s.enqueue(s.jobEvents, coordinatorCall{ctx: ctx, run: func(ctx context.Context) error { return s.worker.HandleJobStarted(ctx, job) }})
	if err != nil {
		return &callbackError{err}
	}
	return nil
}
func (s *coordinatorLoop) HandleJobCompleted(ctx context.Context, job *scaleset.JobCompleted) error {
	err := s.enqueue(s.jobEvents, coordinatorCall{ctx: ctx, run: func(ctx context.Context) error { return s.worker.HandleJobCompleted(ctx, job) }})
	if err != nil {
		return &callbackError{err}
	}
	return nil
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
	for _, character := range []byte(token) {
		if character < 33 || character > 126 {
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
		switch r.URL.Path {
		case "/v1/poll", "/v1/accept", "/v1/decline", "/v1/complete", "/v1/renew", "/v1/job-result":
		default:
			http.NotFound(w, r)
			return
		}
		var request deviceRequest
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096))
		decoder.DisallowUnknownFields()
		if err := decoder.Decode(&request); err != nil {
			http.Error(w, "invalid request", http.StatusBadRequest)
			return
		}
		if decoder.Decode(new(any)) != io.EOF {
			http.Error(w, "invalid request", http.StatusBadRequest)
			return
		}
		if request.Slot < 0 || request.Slot >= maximumAssignments {
			http.Error(w, "invalid worker slot", http.StatusBadRequest)
			return
		}
		var response any
		var err error
		switch r.URL.Path {
		case "/v1/poll":
			select {
			case pollSlots[request.Slot] <- struct{}{}:
				defer func() { <-pollSlots[request.Slot] }()
			default:
				http.Error(w, "one poll per worker slot", http.StatusConflict)
				return
			}
			offer, pollErr := d.poll(r.Context(), request)
			if pollErr != nil {
				err = pollErr
			} else if offer == nil {
				w.WriteHeader(http.StatusNoContent)
				return
			} else {
				response = offer
			}
		case "/v1/accept":
			err = d.invoke(r.Context(), request, func(ctx context.Context, worker *coordinator) error {
				credential, acceptErr := worker.acceptDevice(ctx, request)
				response = credential
				return acceptErr
			})
		case "/v1/complete":
			err = d.invoke(r.Context(), request, func(ctx context.Context, worker *coordinator) error { return worker.completeDevice(ctx, request) })
			response = struct{}{}
		case "/v1/decline":
			err = d.invoke(r.Context(), request, func(_ context.Context, worker *coordinator) error { return worker.declineDevice(request) })
			response = struct{}{}
		case "/v1/job-result":
			err = d.invoke(r.Context(), request, func(_ context.Context, worker *coordinator) error {
				var resultErr error
				response, resultErr = worker.deviceJobResult(request)
				return resultErr
			})
		case "/v1/renew":
			err = d.invokeRenewal(r.Context(), request, func(ctx context.Context, worker *coordinator) error {
				var renewalErr error
				response, renewalErr = worker.renewDevice(ctx, request)
				return renewalErr
			})
		default:
			http.Error(w, "not found", http.StatusNotFound)
			return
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
