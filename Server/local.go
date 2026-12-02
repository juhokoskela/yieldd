package main

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"time"
)

const (
	offerLifetime        = 5 * time.Second
	availabilityLifetime = 30 * time.Second
	registrationLifetime = 30 * time.Second
	localStartupLifetime = 10 * time.Minute
	busyCheckInterval    = 2 * time.Minute
)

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
	FenceIntent   bool       `json:"fence_intent,omitempty"`
	Fenced        bool       `json:"fenced,omitempty"`
	WorkflowRunID int64      `json:"workflow_run_id,omitempty"`
}

// Accept and discard the retired job_succeeded field on upgrade while keeping strict decoding for all other fields.
func (l *localLease) UnmarshalJSON(data []byte) error {
	type alias localLease
	var legacy struct {
		alias
		JobSucceeded *bool `json:"job_succeeded"`
	}
	if _, err := decodeStrictJSON(bytes.NewReader(data), &legacy); err != nil {
		return err
	}
	*l = localLease(legacy.alias)
	return nil
}

func (l *localLease) retired() bool {
	return l.Fenced || l.JobCompleted || (!l.JobStarted && (l.expired() || l.FenceIntent))
}

func (l *localLease) expired() bool {
	remaining, lifetime := time.Until(l.Expires), offerLifetime
	switch l.Phase {
	case localDeclined:
		return true
	case localAccepted:
		lifetime = registrationLifetime
	case localIssued:
		lifetime = localStartupLifetime
	}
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

func (c *coordinator) markBusyConfirmed(name string) {
	if c.busyConfirmedAt == nil {
		c.busyConfirmedAt = make(map[string]time.Time)
	}
	c.busyConfirmedAt[name] = time.Now()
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

func (c *coordinator) acceptDevice(ctx context.Context, request deviceRequest) (*deviceCredential, error) {
	if err := c.checkDevice(request); err != nil {
		return nil, err
	}
	a := c.assigned(request.Runner)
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
	next.Phase, next.Expires = localAccepted, time.Now().UTC().Add(registrationLifetime)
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
	issued.Phase, issued.Expires = localIssued, time.Now().UTC().Add(localStartupLifetime)
	// Persist possible delivery before returning credentials; never issue them a second time.
	issuedLease := *a.lease
	issuedLease.Local, issuedLease.RunnerID = &issued, generated.Runner.ID
	if err := a.replace(&issuedLease); err != nil {
		return nil, err
	}
	a.logger.Info("Local credentials issued", "runner", l.Name, "device", l.Local.DeviceID)
	a.device.redrive(a.state.Owner)
	return &deviceCredential{JIT: generated.EncodedJITConfig}, nil
}

type deviceRunMetadata struct {
	WorkflowRunID int64 `json:"workflow_run_id,omitempty"`
}

func (l *lease) runMetadata(slot int) deviceRunMetadata {
	if l == nil || l.Local == nil || l.Local.Slot != slot {
		return deviceRunMetadata{}
	}
	return deviceRunMetadata{WorkflowRunID: l.Local.WorkflowRunID}
}

type deviceAuthorization struct {
	Continue bool `json:"continue"`
	deviceRunMetadata
}

func (c *coordinator) renewDevice(ctx context.Context, request deviceRequest) (*deviceAuthorization, error) {
	if err := c.checkDevice(request); err != nil {
		return nil, err
	}
	a := c.assigned(request.Runner)
	l := a.lease
	metadata := l.runMetadata(request.Slot)
	if l == nil || l.CleanupIntent || l.Local == nil || l.Local.Slot != request.Slot || l.Local.Phase != localIssued || l.Local.JobCompleted || l.Local.Fenced {
		return &deviceAuthorization{Continue: false, deviceRunMetadata: metadata}, nil
	}
	if checkedAt, ok := a.busyConfirmedAt[l.Name]; ok && !l.Local.FenceIntent && l.Local.JobStarted && !a.demandUnavailable && time.Since(checkedAt) < busyCheckInterval {
		return &deviceAuthorization{Continue: true, deviceRunMetadata: metadata}, nil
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
			a.markBusyConfirmed(l.Name)
		}
		return &deviceAuthorization{Continue: true, deviceRunMetadata: metadata}, nil
	}
	delete(a.busyConfirmedAt, l.Name)
	if l.Local.FenceIntent {
		return &deviceAuthorization{Continue: false, deviceRunMetadata: metadata}, nil
	}
	if l.Local.JobStarted {
		return nil, &deviceError{status: http.StatusServiceUnavailable, message: "GitHub has not confirmed an active runner; execution authorization was not renewed"}
	}
	return &deviceAuthorization{Continue: !l.Local.expired(), deviceRunMetadata: metadata}, nil
}

func (a *assignment) recordLocalJob(id int, workflowRunID int64, completed bool) error {
	l := a.lease
	if l == nil || l.Local == nil || l.Local.Phase != localIssued || l.RunnerID != id {
		return nil
	}
	// A fenced or pending-fence runner cannot be reauthorized by a delayed start event.
	if (l.Local.Fenced || l.Local.FenceIntent) && !completed {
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
	if completed && !next.JobCompleted {
		next.JobCompleted = true
		delete(a.cleanupRetry, l.Name)
		delete(a.fenceDelay, l.Name)
	}
	if !completed && !l.CleanupIntent {
		a.markBusyConfirmed(l.Name)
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
	a := c.assigned(request.Runner)
	l := a.lease
	if l == nil || l.Local == nil {
		return nil
	}
	if l.Local.Slot != request.Slot {
		return &deviceError{status: http.StatusConflict, message: "assignment belongs to another worker slot"}
	}
	if l.CleanupIntent && time.Now().Before(a.cleanupRetry[l.Name].until) {
		return nil
	}
	_, err := a.retireLease(ctx, "", true)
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
	if recoverOnly || (expired && (l.Local.Phase == localAccepted || a.state.Config.LocalOnly || a.hostedBlocked())) {
		if a.state.Config.LocalOnly && l.Local.Phase == localOffered && expired {
			a.logger.Info("Local offer expired; waiting for local capacity", "runner", l.Name)
		}
		return a.retireLease(ctx, "", true)
	}
	if l.Local.Phase == localAccepted {
		a.reportLocalHold("Waiting for local acceptance to finish; undelivered credentials will be cleaned up after expiry")
		return false, nil
	}
	if !expired {
		return false, nil
	}
	var demand int
	if liveDemand != nil {
		demand = *liveDemand
	} else {
		var err error
		if demand, err = a.readPlacementDemand(ctx); err != nil || !a.demandRetryAt.IsZero() {
			return false, err
		}
	}
	if demand <= a.supplyCount()-1 {
		a.refreshOnPlacement = true
		return a.retireLease(ctx, "", true)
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
		return a.retireLease(ctx, "", true)
	}
	// An expired, unaccepted offer never carried credentials, so converting it to hosted provisioning is safe.
	if err := a.saveLocal(nil); err != nil {
		return false, err
	}
	a.logger.Info("Local offer expired; using hosted fallback", "runner", l.Name, "device", a.state.Config.DeviceID, "offer_age", time.Since(l.Created))
	err = a.provisionHosted(ctx)
	return a.lease == nil && err == nil, err
}

func (a *assignment) saveLocal(local *localLease) error {
	nextLease := *a.lease
	nextLease.Local = local
	return a.replace(&nextLease)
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
