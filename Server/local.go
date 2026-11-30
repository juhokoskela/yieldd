package main

import (
	"context"
	"errors"
	"maps"
	"net/http"
	"time"
)

const (
	offerLifetime          = 5 * time.Second
	availabilityLifetime   = 30 * time.Second
	registrationLifetime   = 30 * time.Second
	localStartupLifetime   = 10 * time.Minute
	busyCheckInterval      = 2 * time.Minute
	localContactGrace      = 6 * time.Minute // Includes one minute beyond the Mac's offline authorization grace.
	staleLocalProbeTimeout = 5 * time.Second
)

var expiredSentinel = time.Unix(1, 0).UTC()

type localPhase string

const (
	localOffered  localPhase = "offered"
	localDeclined localPhase = "declined"
	localAccepted localPhase = "accepted"
	localIssued   localPhase = "issued"
)

type localLease struct {
	Slot          int        `json:"slot"`
	DeviceID      string     `json:"device_id"`
	Phase         localPhase `json:"phase"`
	Expires       time.Time  `json:"expires"`
	JobStarted    bool       `json:"job_started,omitempty"`
	JobCompleted  bool       `json:"job_completed,omitempty"`
	JobSucceeded  bool       `json:"job_succeeded,omitempty"`
	FenceIntent   bool       `json:"fence_intent,omitempty"`
	Fenced        bool       `json:"fenced,omitempty"`
	WorkflowRunID int64      `json:"workflow_run_id,omitempty"`
}

func (l *localLease) retired() bool {
	return l.Fenced || l.JobCompleted || (!l.JobStarted && (l.expired() || l.FenceIntent))
}

func (l *localLease) expired() bool {
	remaining := time.Until(l.Expires)
	lifetime := offerLifetime
	switch l.Phase {
	case localDeclined:
		return true
	case localAccepted:
		lifetime = registrationLifetime
	case localIssued:
		lifetime = localStartupLifetime
	}
	// Issued expiry ends startup authorization, not the obligation to confirm guest destruction.
	return remaining <= 0 || remaining > lifetime
}

type deviceRequest struct {
	Slot     int    `json:"slot"`
	DeviceID string `json:"device_id"`
	Owner    string `json:"owner,omitempty"`
	Runner   string `json:"runner,omitempty"`
}

type deviceOffer struct {
	Slot         int    `json:"slot"`
	Owner        string `json:"owner"`
	Runner       string `json:"runner"`
	Repository   string `json:"repository"`
	Platform     string `json:"platform"`
	Architecture string `json:"architecture"`
}

type deviceCredential struct {
	JIT string `json:"jit"`
}

type deviceError struct {
	status  int
	message string
}

func (e *deviceError) Error() string { return e.message }

func (c *coordinator) checkDevice(request deviceRequest) error {
	if request.DeviceID == "" || request.DeviceID != c.state.Config.DeviceID || request.Owner != c.state.Owner || !runnerNamePattern.MatchString(request.Runner) {
		return &deviceError{status: http.StatusConflict, message: "device or coordinator identity does not match"}
	}
	return nil
}

func (c *coordinator) acceptDevice(ctx context.Context, request deviceRequest) (*deviceCredential, error) {
	if err := c.checkDevice(request); err != nil {
		return nil, err
	}
	return c.assigned(request.Runner).accept(ctx, request)
}

func (c *coordinator) declineDevice(request deviceRequest) error {
	if err := c.checkDevice(request); err != nil {
		return err
	}
	a := c.assigned(request.Runner)
	l := a.lease
	if l == nil || l.Local == nil {
		return nil
	}
	if l.Local.Slot != request.Slot || (l.Local.Phase != localOffered && l.Local.Phase != localDeclined) {
		return &deviceError{status: http.StatusConflict, message: "only an unaccepted offer for this worker can be declined"}
	}
	if l.Local.Phase != localDeclined {
		next := *l.Local
		next.Phase = localDeclined
		if err := a.saveLocal(&next); err != nil {
			return err
		}
		c.logger.Info("Local offer declined; reconciling without the acceptance delay", "runner", l.Name, "slot", request.Slot)
	}
	c.device.redrive(c.state.Owner)
	return nil
}

func (a *assignment) accept(ctx context.Context, request deviceRequest) (*deviceCredential, error) {
	l := a.lease
	if a.paused != nil || a.demandUnavailable || l == nil || l.Local == nil || l.Local.Slot != request.Slot || l.CleanupIntent || l.Local.Phase != localOffered || l.Local.expired() {
		return nil, &deviceError{status: http.StatusGone, message: "offer is no longer available; clean up without starting a runner"}
	}
	if a.needsDemandRefresh() || a.possibleSupply() > a.supplyCount() {
		count, err := a.readPlacementDemand(ctx)
		if err != nil {
			return nil, err
		}
		if l.Local.expired() || !a.demandRetryAt.IsZero() || a.surplusAssignments(count, true)[l.Name] {
			return nil, &deviceError{status: http.StatusGone, message: "offer no longer has confirmed demand"}
		}
	}
	next := *l.Local
	next.Phase = localAccepted
	next.Expires = time.Now().UTC().Add(registrationLifetime)
	acceptLatency := time.Since(l.Created)
	if err := a.saveLocal(&next); err != nil {
		return nil, err
	}
	a.logger.Info("Local offer accepted", "runner", l.Name, "device", next.DeviceID, "accept_latency", acceptLatency)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	generated, err := a.generateRegistration(ctx)
	if err != nil {
		return nil, err
	}
	issued := *a.lease.Local
	issued.Phase = localIssued
	issued.Expires = time.Now().UTC().Add(localStartupLifetime)
	// Persist possible delivery before returning credentials. Never issue them a second time.
	issuedLease := *a.lease
	issuedLease.Local, issuedLease.RunnerID = &issued, generated.Runner.ID
	if err := a.replace(&issuedLease); err != nil {
		return nil, err
	}
	a.logger.Info("Local credentials issued", "runner", l.Name, "device", l.Local.DeviceID)
	a.device.redrive(a.state.Owner)
	return &deviceCredential{JIT: generated.EncodedJITConfig}, nil
}

type deviceAuthorization struct {
	Continue      bool  `json:"continue"`
	JobSucceeded  bool  `json:"job_succeeded,omitempty"`
	WorkflowRunID int64 `json:"workflow_run_id,omitempty"`
}

type finalJobResult string

const (
	resultPending     finalJobResult = "pending"
	resultSucceeded   finalJobResult = "succeeded"
	resultUnavailable finalJobResult = "unavailable"
)

type deviceJobResult struct {
	Result finalJobResult `json:"result"`
}

func (l *lease) jobResult(slot int) finalJobResult {
	if l == nil || l.CleanupIntent || l.Local == nil || l.Local.Slot != slot || l.Local.Phase != localIssued {
		return resultUnavailable
	}
	if !l.Local.JobCompleted {
		return resultPending
	}
	if l.Local.JobSucceeded {
		return resultSucceeded
	}
	return resultUnavailable
}

func (c *coordinator) deviceJobResult(request deviceRequest) (deviceJobResult, error) {
	if err := c.checkDevice(request); err != nil {
		return deviceJobResult{}, err
	}
	return deviceJobResult{Result: c.state.Leases[request.Runner].jobResult(request.Slot)}, nil
}

func (c *coordinator) renewDevice(ctx context.Context, request deviceRequest) (*deviceAuthorization, error) {
	if err := c.checkDevice(request); err != nil {
		return nil, err
	}
	return c.assigned(request.Runner).renew(ctx, request)
}
func (a *assignment) renew(ctx context.Context, request deviceRequest) (*deviceAuthorization, error) {
	l := a.lease
	var runID int64
	if l != nil && l.Local != nil {
		runID = l.Local.WorkflowRunID
	}
	if result := l.jobResult(request.Slot); result != resultPending {
		return &deviceAuthorization{JobSucceeded: result == resultSucceeded, WorkflowRunID: runID}, nil
	}
	if l.Local.Fenced {
		return &deviceAuthorization{Continue: false, WorkflowRunID: runID}, nil
	}
	if checkedAt, ok := a.busyConfirmedAt[l.Name]; ok && !l.Local.FenceIntent && l.Local.JobStarted && !a.demandUnavailable && time.Since(checkedAt) < busyCheckInterval {
		a.noteLocalContact(l.Name)
		return &deviceAuthorization{Continue: true, WorkflowRunID: runID}, nil
	}
	busy, err := a.bootstrap.runnerBusy(ctx, a.state.Config.Repository, l.RunnerID)
	if err != nil {
		return nil, err
	}
	if busy {
		wasStarted := l.Local.JobStarted
		if err := a.promoteToStarted(); err != nil {
			return nil, err
		}
		if wasStarted {
			if a.busyConfirmedAt == nil {
				a.busyConfirmedAt = make(map[string]time.Time)
			}
			a.busyConfirmedAt[l.Name] = time.Now()
		}
		a.noteLocalContact(l.Name)
		return &deviceAuthorization{Continue: true, WorkflowRunID: runID}, nil
	}
	delete(a.busyConfirmedAt, l.Name)
	if !l.Local.JobStarted && l.Local.expired() {
		if err := a.retractExpiredLocal(); err != nil {
			return nil, err
		}
		return &deviceAuthorization{WorkflowRunID: runID}, nil
	}
	if l.Local.FenceIntent {
		return &deviceAuthorization{Continue: false, WorkflowRunID: runID}, nil
	}
	if l.Local.JobStarted {
		// An idle response can lag a start event. Do not grant more execution
		// time, but let the Mac's offline grace absorb temporary inconsistency.
		return nil, &deviceError{status: http.StatusServiceUnavailable, message: "GitHub has not confirmed an active runner; execution authorization was not renewed"}
	}
	return &deviceAuthorization{Continue: true, WorkflowRunID: runID}, nil
}

type localJobEvent uint8

const (
	jobStarted localJobEvent = iota
	jobUnsuccessful
	jobSucceeded
)

func (a *assignment) recordLocalJob(id int, workflowRunID int64, event localJobEvent) error {
	l := a.lease
	if l == nil || l.Local == nil || l.Local.Phase != localIssued || l.RunnerID != id {
		return nil
	}
	if (l.Local.Fenced || l.Local.FenceIntent) && event == jobStarted {
		// A fenced or pending-fence runner cannot be reauthorized by a delayed start event;
		// preserve WorkflowRunID if useful, without setting JobStarted or arming the cache.
		if l.Local.FenceIntent && workflowRunID > 0 && l.Local.WorkflowRunID == 0 {
			next := *l.Local
			next.WorkflowRunID = workflowRunID
			return a.saveLocal(&next)
		}
		return nil
	}
	next := *l.Local
	next.JobStarted = true
	if workflowRunID > 0 && next.WorkflowRunID == 0 {
		next.WorkflowRunID = workflowRunID
	}
	if event != jobStarted && !next.JobCompleted {
		next.JobCompleted = true
		next.JobSucceeded = event == jobSucceeded
		// Job completion unblocks any pending local busy-cleanup backoff immediately.
		delete(a.cleanupRetry, l.Name)
		delete(a.fenceDelay, l.Name)
	}
	if event == jobStarted && !l.CleanupIntent && !l.Local.JobStarted {
		if a.busyConfirmedAt == nil {
			a.busyConfirmedAt = make(map[string]time.Time)
		}
		a.busyConfirmedAt[l.Name] = time.Now()
	}
	if next == *l.Local {
		return nil
	}
	return a.saveLocal(&next)
}

func (c *coordinator) completeDevice(ctx context.Context, request deviceRequest) error {
	if err := c.checkDevice(request); err != nil {
		return err
	}
	return c.assigned(request.Runner).complete(ctx, request)
}
func (a *assignment) complete(ctx context.Context, request deviceRequest) error {
	l := a.lease
	if l == nil || l.Local == nil {
		// Completion is idempotent, including a lost response after clearing the lease.
		return nil
	}
	if l.Local.Slot != request.Slot {
		return &deviceError{status: http.StatusConflict, message: "assignment belongs to another worker slot"}
	}
	if l.CleanupIntent && time.Now().Before(a.cleanupRetry[l.Name].until) {
		return nil
	}
	if err := a.beginCleanup(""); err != nil {
		return err
	}
	_, err := a.finishCleanup(ctx, true)
	if errors.Is(err, runnerStillBusy) {
		a.scheduleCleanupRetry(l.Name)
		a.logger.Info("Local cleanup recorded; waiting asynchronously for GitHub runner to become idle before removal", "runner", l.Name)
		return nil
	}
	return err
}

func (a *assignment) reconcileLocal(ctx context.Context, recoverOnly bool, liveDemand *int) (bool, error) {
	l := a.lease
	if l.Local.Phase == localIssued {
		a.reportLocalHold("Local assignment retains its slot until the Mac confirms guest destruction")
		if recoverOnly {
			return false, errors.New("local credentials may be in use; reconnect the assigned Mac to destroy its guest and acknowledge cleanup")
		}
		return false, nil
	}
	expired := l.Local.expired()
	if l.Local.Phase == localOffered && expired && !recoverOnly {
		a.device.expireAllAvailability()
	}
	retire := recoverOnly || (expired && (l.Local.Phase == localAccepted || a.state.Config.LocalOnly || a.hostedBlocked()))
	if retire {
		if err := a.beginCleanup(""); err != nil {
			return false, err
		}
		if a.state.Config.LocalOnly && l.Local.Phase == localOffered && expired {
			a.logger.Info("Local offer expired; waiting for local capacity", "runner", l.Name)
		}
		return a.finishCleanup(ctx, true)
	}
	if l.Local.Phase == localAccepted {
		a.reportLocalHold("Waiting for local acceptance to finish; undelivered credentials will be cleaned up after expiry")
		return false, nil
	}
	if !expired {
		return false, nil
	}
	// Confirm live GitHub scale-set demand before fencing siblings or converting to paid hosted fallback.
	var demand int
	if liveDemand != nil {
		demand = *liveDemand
	} else {
		var err error
		demand, err = a.readPlacementDemand(ctx)
		if err != nil {
			return false, err
		}
		if !a.demandRetryAt.IsZero() {
			return false, nil
		}
	}
	// Supply count includes this expired offer, so subtract 1 to check whether
	// remaining active runners already cover live demand.
	if demand <= a.supplyCount()-1 {
		a.refreshOnPlacement = true
		if err := a.beginCleanup(""); err != nil {
			return false, err
		}
		return a.finishCleanup(ctx, true)
	}
	ready, err := a.fenceExpiredLocalForOverflow(ctx, demand+1)
	if err != nil {
		return false, err
	}
	if !ready {
		a.fenceBlockedOffer = l.Name
		a.device.forget(a.state.Owner)
		return false, nil
	}
	if demand <= a.possibleSupply()-1 {
		a.refreshOnPlacement = true
		if err := a.beginCleanup(""); err != nil {
			return false, err
		}
		return a.finishCleanup(ctx, true)
	}
	// An expired, unaccepted offer never carried credentials. Convert it to hosted provisioning.
	if err := a.saveLocal(nil); err != nil {
		return false, err
	}
	a.logger.Info("Local offer expired; using hosted fallback", "runner", l.Name, "device", a.state.Config.DeviceID, "offer_age", time.Since(l.Created))
	err = a.provisionHosted(ctx)
	return a.lease == nil && err == nil, err
}

func (a *assignment) noteObservedExpired() {
	l := a.lease
	if l == nil || l.Local == nil || l.Local.Expires.Equal(expiredSentinel) {
		return
	}
	if a.observedExpired == nil {
		a.observedExpired = make(map[string]time.Time)
	}
	a.observedExpired[l.Name] = l.Local.Expires
}

func (a *assignment) retractExpiredLocal() error {
	if a.lease == nil {
		return nil
	}
	name := a.lease.Name
	if err := a.retractExpiredLocals([]string{name}); err != nil {
		return err
	}
	a.lease = a.state.Leases[name]
	return nil
}

// Persist all observed startup expiries in one journal write, recording every
// observation first so a write failure still preserves sibling expiries across reload.
func (c *coordinator) retractExpiredLocals(names []string) error {
	var targets []*lease
	for _, name := range names {
		l := c.state.Leases[name]
		if l == nil || l.Local == nil || l.Local.Expires.Equal(expiredSentinel) {
			continue
		}
		c.assigned(name).noteObservedExpired()
		targets = append(targets, l)
	}
	if len(targets) == 0 {
		return nil
	}
	next := *c.state
	next.Leases = maps.Clone(c.state.Leases)
	for _, l := range targets {
		nextLocal := *l.Local
		nextLocal.Expires = expiredSentinel
		nextLease := *l
		nextLease.Local = &nextLocal
		if err := l.validateTransition(&nextLease); err != nil {
			return err
		}
		next.Leases[l.Name] = &nextLease
	}
	if err := c.save(&next); err != nil {
		return &journalWriteError{err}
	}
	for _, l := range targets {
		delete(c.observedExpired, l.Name)
	}
	*c.state = next
	c.device.update(c.state)
	return nil
}

func (a *assignment) saveLocal(local *localLease) error {
	started := local != nil && local.JobStarted && !a.lease.Local.JobStarted
	nextLease := *a.lease
	nextLease.Local = local
	if err := a.replace(&nextLease); err != nil {
		return err
	}
	if started {
		a.noteLocalContact(nextLease.Name)
	}
	return nil
}

func (a *assignment) reportLocalHold(message string) {
	l := a.lease
	if a.reportedLocalHold[l.Name] == l.Local.Phase {
		return
	}
	if a.reportedLocalHold == nil {
		a.reportedLocalHold = make(map[string]localPhase)
	}
	a.reportedLocalHold[l.Name] = l.Local.Phase
	a.logger.Warn(message, "runner", l.Name, "phase", l.Local.Phase)
}

func (c *coordinator) noteLocalContact(name string) {
	if c.localProbeAfter == nil {
		c.localProbeAfter = make(map[string]time.Time)
	}
	c.localProbeAfter[name] = time.Now().Add(localContactGrace)
}

// Probe at most one runner per placement turn. A failed lookup retains supply and
// delays this runner's next probe so other stale leases can be checked.
func (c *coordinator) probeStaleLocal(ctx context.Context) (bool, error) {
	var candidate *lease
	now := time.Now()
	for name, l := range c.state.Leases {
		local := l.Local
		if local == nil || local.Phase != localIssued || !local.JobStarted || local.JobCompleted || local.Fenced || l.CleanupIntent {
			continue
		}
		after, known := c.localProbeAfter[name]
		if !known {
			c.noteLocalContact(name)
			continue
		}
		if now.Before(after) {
			continue
		}
		if candidate == nil || after.Before(c.localProbeAfter[candidate.Name]) || (after.Equal(c.localProbeAfter[candidate.Name]) && name < candidate.Name) {
			candidate = l
		}
	}
	if candidate == nil {
		return false, nil
	}
	name := candidate.Name
	probeCtx, cancel := context.WithTimeout(ctx, staleLocalProbeTimeout)
	defer cancel()
	runner, err := c.runners.GetRunnerByName(probeCtx, name)
	if err != nil {
		c.localProbeAfter[name] = time.Now().Add(cleanupRetryDelay)
		c.logger.Warn("Could not verify stale local runner", "runner", name, "error", &sdkError{"look up local runner", err})
		return false, nil
	}
	if runner != nil {
		c.noteLocalContact(name)
		return false, nil
	}
	next := *candidate.Local
	next.FenceIntent, next.Fenced = false, true
	if err := c.assigned(name).saveLocal(&next); err != nil {
		return false, err
	}
	c.logger.Warn("Fenced absent local runner after contact expired", "runner", name)
	return true, nil
}
