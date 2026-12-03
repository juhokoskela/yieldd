package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"slices"
	"sync"
	"time"

	"github.com/actions/scaleset"
	"github.com/google/uuid"
)

type runnerAPI interface {
	GetRunnerScaleSetByID(context.Context, int) (*scaleset.RunnerScaleSet, error)
	GenerateJitRunnerConfig(context.Context, *scaleset.RunnerScaleSetJitRunnerSetting, int) (*scaleset.RunnerScaleSetJitRunnerConfig, error)
	GetRunnerByName(context.Context, string) (*scaleset.RunnerReference, error)
	RemoveRunner(context.Context, int64) error
}

type bootstrapAPI interface {
	putSecret(context.Context, string, string) error
	deleteSecret(context.Context, string) error
	dispatch(context.Context, *lease, string) (int64, error)
	findRun(context.Context, *lease) (*workflowRun, error)
	// Status reads may run concurrently; all other operations stay serialized.
	getRun(context.Context, int64) (*workflowRun, error)
	cancelRun(context.Context, int64) error
	runnerBusy(context.Context, string, int) (bool, error)
}

const (
	maximumAssignments            = 16
	maximumLeases                 = maximumAssignments * 2
	defaultMaxFallbackRunners     = 1
	verificationMaximumRetryDelay = time.Minute
	hostedMaximumBackoffDelay     = 10 * time.Minute
)

var bootstrapIdentityMismatch = errors.New("bootstrap run identity does not match its lease")

// One event loop owns every assignment in a repository/platform queue.
type coordinator struct {
	state                  *state
	save                   func(*state) error
	runners                runnerAPI
	bootstrap              bootstrapAPI
	logger                 *slog.Logger
	device                 *deviceQueue
	reportedLocalHold      map[string]localPhase
	refreshDemand          bool
	refreshOnPlacement     bool
	demandUnavailable      bool
	paused                 error
	unverifiedRunners      []string
	verificationRetryAt    time.Time
	verificationRetryDelay time.Duration
	maxFallbackRunners     int
	demandRetryAt          time.Time
	fenceRetryAt           map[string]time.Time
	fenceBlockedOffer      string
	cleanupRetry           map[string]leaseRetry
	fenceDelay             map[string]time.Duration
	hostedBackoffUntil     time.Time
	hostedRateLimitUntil   time.Time
	hostedBackoffDelay     time.Duration
	lastHostedFailure      time.Time
	hostedDisabled         bool
	fenceAttempted         bool
	fenceContinuation      bool
	priorRuns              map[string]*bootstrapRunResult
	localProbeAfter        map[string]time.Time
	busyConfirmedAt        map[string]time.Time
	observedExpired        map[string]time.Time
	pendingCleanupIntent   *lease
	pendingHostedCleanup   *lease
}

type assignment struct {
	*coordinator
	lease              *lease
	deferHostedCleanup bool
}

type journalWriteError struct{ cause error }

func (e *journalWriteError) Error() string { return e.cause.Error() }
func (e *journalWriteError) Unwrap() error { return e.cause }

func isJournalWrite(err error) bool {
	var journal *journalWriteError
	return errors.As(err, &journal)
}

func (c *coordinator) carryRuntimeLimits(previous *coordinator) {
	if previous == nil {
		return
	}
	c.hostedDisabled = previous.hostedDisabled
	c.hostedBackoffUntil = previous.hostedBackoffUntil
	c.hostedRateLimitUntil = previous.hostedRateLimitUntil
	c.hostedBackoffDelay = previous.hostedBackoffDelay
	c.lastHostedFailure = previous.lastHostedFailure
	if previous.paused != nil && !isJournalWrite(previous.paused) {
		c.paused = previous.paused
		c.unverifiedRunners = slices.Clone(previous.unverifiedRunners)
		c.verificationRetryAt = previous.verificationRetryAt
		c.verificationRetryDelay = previous.verificationRetryDelay
	}
	// The same registration keeps its contact deadline. Placement verifies absence again before fencing.
	for name, deadline := range previous.localProbeAfter {
		old, restored := previous.state.Leases[name], c.state.Leases[name]
		if !old.canProbeLocal() || !restored.canProbeLocal() || old.validateTransition(restored) != nil {
			continue
		}
		if c.localProbeAfter == nil {
			c.localProbeAfter = make(map[string]time.Time)
		}
		c.localProbeAfter[name] = deadline
	}
	for name, retry := range previous.cleanupRetry {
		if l := c.state.Leases[name]; l != nil && l.CleanupIntent {
			if c.cleanupRetry == nil {
				c.cleanupRetry = make(map[string]leaseRetry)
			}
			c.cleanupRetry[name] = retry
		}
	}
	if pending := previous.pendingHostedCleanup; pending != nil && c.state.Leases[pending.Name] == nil {
		if err := c.applyHostedCleanupOutcome(pending); err != nil && (c.paused == nil || c.verificationPaused()) {
			c.paused = err
			c.unverifiedRunners = nil
			c.verificationRetryAt, c.verificationRetryDelay = time.Time{}, 0
		}
	}
}

func (c *coordinator) verificationPaused() bool { return retryableBootstrapVerification(c.paused) }
func (c *coordinator) fallbackFull() bool       { return c.fallbackCount() >= c.maxFallbackRunners }
func (c *coordinator) assigned(name string) *assignment {
	return &assignment{coordinator: c, lease: c.state.Leases[name]}
}
func (c *coordinator) names() []string { return slices.Sorted(maps.Keys(c.state.Leases)) }

func (c *coordinator) countLeases(match func(*lease) bool) int {
	n := 0
	for _, l := range c.state.Leases {
		if match(l) {
			n++
		}
	}
	return n
}

func (c *coordinator) hasLease(match func(*lease) bool) bool {
	for _, l := range c.state.Leases {
		if match(l) {
			return true
		}
	}
	return false
}

func (c *coordinator) fallbackCount() int {
	return c.countLeases(func(l *lease) bool { return l.Local == nil })
}

func (c *coordinator) hasPendingOffer() bool {
	return c.hasLease(func(l *lease) bool { return l.Local != nil && !l.CleanupIntent && l.Local.Phase != localIssued })
}

func (c *coordinator) hasActiveLocal() bool {
	return c.hasLease(func(l *lease) bool {
		return l.Local != nil && (l.Local.Phase == localIssued || l.Local.Phase == localAccepted)
	})
}

// An issued runner accounts for one job even before its start event arrives; retired/fenced leases stop counting as supply.
func (l *lease) countsAsSupply() bool {
	if l == nil {
		return false
	}
	if l.CleanupIntent {
		return l.Local != nil && l.Local.Phase == localIssued && !l.Local.JobCompleted && !l.Local.Fenced
	}
	if local := l.Local; local != nil && local.Phase == localIssued {
		return !local.retired()
	}
	return true
}

func (c *coordinator) supplyCount() int {
	return c.countLeases((*lease).countsAsSupply)
}

func (c *coordinator) possibleSupply() int {
	return c.countLeases(func(l *lease) bool { return l.countsAsSupply() || l.needsFence() })
}

func (l *lease) terminalHostedFault() bool {
	return l.Local == nil && (l.Conclusion == "rejected" || (l.Conclusion == "startup_failure" && l.RunID != 0))
}

func (c *coordinator) hostedBlocked() bool {
	if c.hostedDisabled || c.hostedBackoffActive() || c.fallbackFull() {
		return true
	}
	return c.hasLease(func(l *lease) bool {
		return l.CleanupIntent && (l.terminalHostedFault() || l.Conclusion == "rate_limited")
	})
}

func (c *coordinator) waitForPlacement(countsAgree bool) bool {
	if !c.state.Config.LocalOnly && !c.hostedBlocked() {
		return false
	}
	c.refreshOnPlacement = true
	if countsAgree {
		c.refreshDemand = false
	}
	if c.state.Config.DeviceID != "" {
		c.device.wait(c.state.Owner)
	}
	return true
}

func (c *coordinator) hostedRetryAt() time.Time {
	if c.hostedRateLimitUntil.After(c.hostedBackoffUntil) {
		return c.hostedRateLimitUntil
	}
	return c.hostedBackoffUntil
}

func (c *coordinator) hostedBackoffActive() bool { return !c.hostedRetryAt().IsZero() }

type leaseRetry struct {
	until time.Time
	delay time.Duration
}

func nextRetryDelay(previous time.Duration) time.Duration {
	return nextBackoff(previous, cleanupRetryDelay, verificationMaximumRetryDelay)
}

func (c *coordinator) setCleanupRetry(name string, delay time.Duration) {
	if c.cleanupRetry == nil {
		c.cleanupRetry = make(map[string]leaseRetry)
	}
	c.cleanupRetry[name] = leaseRetry{until: time.Now().Add(delay), delay: delay}
}

func (c *coordinator) scheduleCleanupRetry(name string) {
	c.setCleanupRetry(name, nextRetryDelay(c.cleanupRetry[name].delay))
}

func (c *coordinator) scheduleRetryAfterLocalCleanup(ctx context.Context, name string, err error) {
	if !errors.Is(err, runnerStillBusy) && ctx.Err() != context.DeadlineExceeded {
		c.setCleanupRetry(name, cleanupRetryDelay)
		return
	}
	c.scheduleCleanupRetry(name)
}

func (c *coordinator) needsDemandRefresh() bool {
	return c.refreshDemand || c.hasLease(func(l *lease) bool {
		return l.CleanupIntent && l.Local != nil && l.Local.Phase == localIssued
	})
}

// Started jobs and dispatched bootstraps are reconciled rather than stopped just because demand dropped.
func (c *coordinator) surplusAssignments(count int, reserveExpired bool) map[string]bool {
	count = max(count, 0)
	var idle, pending []string
	uncertain := 0
	for _, name := range c.names() {
		l := c.state.Leases[name]
		if !l.countsAsSupply() {
			if reserveExpired && l.needsFence() {
				uncertain++
			}
			continue
		}
		if l.CleanupIntent {
			if !l.Local.JobStarted {
				uncertain++
			} else {
				count--
			}
			continue
		}
		if local := l.Local; local != nil && local.Phase == localIssued {
			if !local.JobStarted {
				idle = append(idle, name)
				continue
			}
		} else if !l.DispatchIntent {
			pending = append(pending, name)
			continue
		}
		count--
	}
	retire := make(map[string]bool)
	for _, name := range idle {
		if count <= 0 {
			retire[name] = true
		}
		count--
	}
	count -= uncertain
	for _, name := range pending {
		if count > 0 {
			count--
		} else {
			retire[name] = true
		}
	}
	return retire
}

// Publish the complete journal before changing the event loop's view.
func (a *assignment) replace(nextLease *lease) error {
	if a.lease != nil {
		if err := a.lease.validateTransition(nextLease); err != nil {
			return err
		}
	}
	next := *a.state
	next.Leases = maps.Clone(a.state.Leases)
	if next.Leases == nil {
		next.Leases = make(map[string]*lease)
	}
	if nextLease == nil {
		delete(next.Leases, a.lease.Name)
	} else {
		next.Leases[nextLease.Name] = nextLease
	}
	if err := a.save(&next); err != nil {
		return &journalWriteError{err}
	}
	if a.lease != nil && !a.fenceRetryAt[a.lease.Name].IsZero() && (nextLease == nil || !nextLease.needsFence()) {
		delete(a.fenceRetryAt, a.lease.Name)
		delete(a.fenceDelay, a.lease.Name)
		a.refreshDemand = true
		a.fenceBlockedOffer = ""
		a.device.redrive(a.state.Owner)
	}
	if nextLease == nil {
		delete(a.localProbeAfter, a.lease.Name)
		delete(a.busyConfirmedAt, a.lease.Name)
		delete(a.observedExpired, a.lease.Name)
		delete(a.cleanupRetry, a.lease.Name)
		delete(a.fenceDelay, a.lease.Name)
	}

	*a.state = next
	a.lease = nextLease
	a.device.update(a.state)
	return nil
}

func (c *coordinator) recordStart(job *scaleset.JobStarted) error {
	return c.assigned(job.RunnerName).recordLocalJob(job.RunnerID, job.WorkflowRunID, false)
}

func (c *coordinator) HandleJobStarted(_ context.Context, job *scaleset.JobStarted) error {
	if err := c.recordStart(job); err != nil {
		return err
	}
	c.logger.Info("Job started", "runner", job.RunnerName, "workflow_run", job.WorkflowRunID)
	return nil
}

func (c *coordinator) recordCompletion(job *scaleset.JobCompleted) error {
	return c.assigned(job.RunnerName).recordLocalJob(job.RunnerID, job.WorkflowRunID, true)
}

func (c *coordinator) HandleJobCompleted(_ context.Context, job *scaleset.JobCompleted) error {
	if err := c.recordCompletion(job); err != nil {
		return err
	}
	c.logger.Info("Job completed", "runner", job.RunnerName, "workflow_run", job.WorkflowRunID, "result", job.Result)
	return nil
}

func (c *coordinator) reconcile(ctx context.Context, recoverOnly bool) (bool, error) {
	var failures []error
	for _, name := range c.names() {
		if err := ctx.Err(); err != nil {
			return false, errors.Join(append(failures, err)...)
		}
		if _, err := c.assigned(name).reconcile(ctx, recoverOnly); err != nil {
			failures = append(failures, err)
			if isJournalWrite(err) {
				return false, errors.Join(failures...)
			}
		}
	}
	return len(c.state.Leases) == 0, errors.Join(failures...)
}

func (c *coordinator) HandleDesiredRunnerCount(ctx context.Context, count int) (int, error) {
	verificationPaused := c.verificationPaused()
	retryDue := verificationPaused && !time.Now().Before(c.verificationRetryAt)
	previousRunners := c.unverifiedRunners
	err := c.reconcileAndProvision(ctx, count)
	if ctx.Err() == context.Canceled && !isJournalWrite(err) {
		err = ctx.Err()
	}
	retryable := c.paused == nil || verificationPaused
	switch {
	case retryable && retryableBootstrapVerification(err):
		if !verificationPaused || retryDue {
			c.verificationRetryDelay = nextRetryDelay(c.verificationRetryDelay)
			c.verificationRetryAt = time.Now().Add(c.verificationRetryDelay)
		}
		if !verificationPaused || !slices.Equal(previousRunners, c.unverifiedRunners) || retryDue && c.verificationRetryDelay == verificationMaximumRetryDelay {
			c.logger.Warn("Bootstrap status unverified; provisioning paused for automatic retry", "runners", c.unverifiedRunners, "retry_delay", c.verificationRetryDelay, "error", err)
		}
		c.paused = err
	case err != nil && !isJournalWrite(err) && !onlyCancellation(err) && c.hasActiveLocal():
		if retryable {
			c.logger.Error("Queue provisioning paused; issued local runners can finish. Resolve the error and restart to resume", "error", err)
			c.paused = err
		}
	default:
		return len(c.state.Leases), err
	}
	c.device.forget(c.state.Owner)
	return len(c.state.Leases), nil
}

func (c *coordinator) expireHostedBackoff() {
	if until := c.hostedRetryAt(); !until.IsZero() && !time.Now().Before(until) {
		c.hostedRateLimitUntil, c.hostedBackoffUntil, c.refreshDemand = time.Time{}, time.Time{}, true
	}
}

func (c *coordinator) reconcileAndProvision(ctx context.Context, count int) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	c.expireHostedBackoff()
	c.fenceAttempted, c.fenceContinuation = false, false
	previousRuns := c.priorRuns
	c.priorRuns = nil
	if count == 0 {
		c.refreshOnPlacement = false
		c.device.forget(c.state.Owner)
	}
	if c.fallbackCount() != 0 && !c.device.canClaim(c.state.Owner) {
		c.device.setVerifying(c.state.Owner, true)
		defer c.device.setVerifying(c.state.Owner, false)
	}
	// Revoke grants for known surplus before hosted cleanup can fail. Demand
	// that still needs a provider read waits until cleanup has run.
	hostedCleanup := c.nextHostedCleanup()
	completed, hostedCleanupAttempted, hostedCleanupCompleted, hostedProvisioned, verificationPending := false, false, false, false, false
	retryLater := c.verificationPaused() && time.Now().Before(c.verificationRetryAt)
	var unverifiedRunners []string
	var failures []error
	listenerCount := count
	if count == 0 || c.demandUnavailable || c.paused != nil {
		c.demandRetryAt = time.Time{}
	}
	fullHosted := c.state.Config.DeviceID == "" && c.fallbackFull()
	canUseCount := !c.demandUnavailable && (c.paused == nil || count == 0)
	needsRefresh := canUseCount && count > 0 && !fullHosted && (c.needsDemandRefresh() || !c.demandRetryAt.IsZero())
	demandRefreshed := false
	if needsRefresh && hostedCleanup == nil {
		var err error
		if count, err = c.readPlacementDemand(ctx); err != nil {
			return err
		}
		if ctx.Err() == context.DeadlineExceeded && !c.demandRetryAt.IsZero() {
			return nil
		}
		if c.demandRetryAt.IsZero() {
			demandRefreshed = true
			if count != listenerCount {
				c.refreshOnPlacement = true
			}
		}
	}
	var surplus map[string]bool
	if canUseCount && c.demandRetryAt.IsZero() && (!needsRefresh || demandRefreshed) {
		surplus = c.surplusAssignments(count, false)
		var idle []string
		for name := range surplus {
			if c.state.Leases[name].Local.awaitingStart() {
				idle = append(idle, name)
			}
		}
		if err := c.retractExpiredLocals(idle); err != nil {
			return err
		}
	}
	if hostedCleanup != nil {
		done, err := hostedCleanup.finishCleanup(ctx, false)
		if err == nil && done && c.paused != nil && !c.verificationPaused() && len(c.state.Leases) == 0 {
			return c.paused
		}
		if c.nextHostedCleanup() != nil || (err == nil && (!done || count > 0 && !c.demandUnavailable)) {
			c.device.redrive(c.state.Owner)
		}
		return err
	}
	var runs map[string]*bootstrapRunResult
	if !retryLater {
		runs = c.lookupBootstrapRuns(ctx, previousRuns)
		defer func() {
			if c.fenceContinuation {
				c.priorRuns = runs
			}
		}()
		if ctx.Err() == context.DeadlineExceeded {
			for _, name := range c.names() {
				if result := runs[name]; result != nil && result.err != nil {
					unverifiedRunners = append(unverifiedRunners, name)
					var missing *missingWorkflowRun
					if errors.As(result.err, &missing) {
						failures = append(failures, statusReadError(ctx.Err()))
					} else {
						failures = append(failures, statusReadError(result.err))
					}
				}
			}
			if len(failures) > 0 {
				c.unverifiedRunners = unverifiedRunners
				return errors.Join(failures...)
			}
		}
	}
	names := c.names()
	priority := func(name string) int {
		l := c.state.Leases[name]
		if l.DispatchIntent {
			return 0
		}
		if l.CleanupIntent {
			return 1
		}
		return 2
	}
	slices.SortStableFunc(names, func(a, b string) int { return priority(a) - priority(b) })
	provisioningPaused := c.paused != nil
	cleanupRetryScheduled := false
	for _, name := range names {
		if ctx.Err() != nil {
			break
		}
		a := c.assigned(name)
		a.deferHostedCleanup = hostedCleanupAttempted || time.Now().Before(c.cleanupRetry[name].until)
		l := a.lease
		local := l.Local
		if retryLater && l.DispatchIntent && !l.CleanupIntent {
			verificationPending = true
			if slices.Contains(c.unverifiedRunners, name) {
				unverifiedRunners = append(unverifiedRunners, name)
			}
			continue
		}
		if local != nil && !l.CleanupIntent && (local.Phase == localOffered || local.Phase == localDeclined) &&
			(!c.demandRetryAt.IsZero() || (!surplus[name] && completed && !provisioningPaused)) {
			continue
		}
		if local != nil && l.CleanupIntent && time.Now().Before(c.cleanupRetry[name].until) {
			continue
		}
		recoverOnly := (surplus[name] || provisioningPaused || c.demandUnavailable) && !l.DispatchIntent && (local == nil || local.Phase != localIssued)
		var liveDemand *int
		if demandRefreshed {
			liveDemand = &count
		}
		done, err := a.reconcileWithRun(ctx, recoverOnly, runs[name], liveDemand)
		if local == nil && !a.deferHostedCleanup && (done || a.lease != nil && a.lease.CleanupIntent) {
			hostedCleanupAttempted, hostedCleanupCompleted = true, done
		}
		provisioningPaused = provisioningPaused || (local == nil && err != nil)
		hostedProvisioned = hostedProvisioned || (!l.DispatchIntent && a.lease != nil && a.lease.DispatchIntent)
		if retryableBootstrapVerification(err) {
			unverifiedRunners = append(unverifiedRunners, name)
		}
		if err != nil && a.lease != nil && a.lease.Local != nil && a.lease.CleanupIntent && retryableCleanupFailure(err) {
			cleanupRetryScheduled = true
			c.scheduleRetryAfterLocalCleanup(ctx, name, err)
			c.logger.Warn("Local cleanup retained for retry", "runner", name, "retry_delay", c.cleanupRetry[name].delay, "error", err)
			continue
		}
		if err != nil {
			if local != nil && l.CleanupIntent && !isJournalWrite(err) && !onlyCancellation(err) {
				c.scheduleCleanupRetry(name)
			}
			failures = append(failures, err)
			if isJournalWrite(err) {
				return errors.Join(failures...)
			}
			if ctx.Err() != nil {
				c.unverifiedRunners = unverifiedRunners
				return errors.Join(failures...)
			}
			if onlyCancellation(err) {
				return err
			}
			continue
		}
		if done && local != nil && (local.Phase == localOffered || local.Phase == localDeclined) && local.expired() && !c.state.Config.LocalOnly &&
			count > 0 && !provisioningPaused && !c.demandUnavailable && c.hostedBlocked() {
			c.refreshDemand = true
			c.device.wait(c.state.Owner)
		}
		completed = completed || (done && !(c.state.Config.LocalOnly && local != nil && local.Phase != localIssued))
	}
	if ctx.Err() != nil {
		if ctx.Err() == context.DeadlineExceeded {
			c.device.forget(c.state.Owner)
			if !cleanupRetryScheduled && len(c.fenceRetryAt) == 0 && c.demandRetryAt.IsZero() && len(failures) == 0 {
				c.demandRetryAt = time.Now().Add(cleanupRetryDelay)
			}
			c.unverifiedRunners = unverifiedRunners
			return errors.Join(failures...)
		}
		return errors.Join(append(failures, ctx.Err())...)
	}
	if hostedCleanupCompleted && c.nextHostedCleanup() != nil {
		c.device.redrive(c.state.Owner)
	}
	c.unverifiedRunners = unverifiedRunners
	if err := errors.Join(failures...); err != nil {
		return err
	}
	if verificationPending {
		return c.paused
	}
	if c.verificationPaused() {
		c.paused, c.verificationRetryAt, c.verificationRetryDelay = nil, time.Time{}, 0
		c.logger.Info("Bootstrap status verified; provisioning resumed")
	}
	if c.paused != nil {
		if c.hasActiveLocal() {
			return nil
		}
		return c.paused
	}
	if c.demandUnavailable {
		c.device.forget(c.state.Owner)
		return nil
	}
	if hostedProvisioned {
		c.device.redrive(c.state.Owner)
		return nil
	}
	if completed {
		if listenerCount > 0 && c.needsDemandRefresh() {
			c.device.redrive(c.state.Owner)
		}
		return nil
	}
	if !c.demandRetryAt.IsZero() || fullHosted {
		return nil
	}
	if provisioningPaused && c.needsDemandRefresh() && count > 0 {
		c.device.redrive(c.state.Owner)
		return nil
	}
	countsAgree := count == listenerCount
	count = min(count, maximumAssignments)
	if count > 0 {
		fenced, err := c.probeStaleLocal(ctx)
		if err != nil {
			return err
		}
		if fenced {
			c.refreshDemand = true
			demandRefreshed = false
		}
	}
	if count <= c.supplyCount() {
		c.refreshOnPlacement = !countsAgree
		if count > 0 && countsAgree {
			c.refreshDemand = false
		}
		c.device.forget(c.state.Owner)
		return nil
	}
	// Registration runs on the queue's event loop, so offer the next worker only after issuance completes.
	if c.hasPendingOffer() || len(c.state.Leases) >= maximumLeases {
		return nil
	}
	c.device.setVerifying(c.state.Owner, false)
	if (c.state.Config.DeviceID == "" || !c.device.canClaim(c.state.Owner)) && c.waitForPlacement(countsAgree) {
		return nil
	}
	if !demandRefreshed && (c.refreshDemand || c.refreshOnPlacement || c.supplyCount() < len(c.state.Leases)) {
		refreshed, err := c.readPlacementDemand(ctx)
		if err != nil {
			return err
		}
		if !c.demandRetryAt.IsZero() {
			return nil
		}
		count = min(refreshed, maximumAssignments)
		if count <= c.supplyCount() {
			c.refreshOnPlacement = refreshed != listenerCount
			c.device.forget(c.state.Owner)
			return nil
		}
	}
	if err := ctx.Err(); err != nil {
		if err == context.DeadlineExceeded {
			c.device.forget(c.state.Owner)
			c.demandRetryAt = time.Now().Add(cleanupRetryDelay)
			return nil
		}
		return err
	}
	if c.refreshOnPlacement {
		c.refreshOnPlacement, c.refreshDemand = false, true
	}
	ready, err := c.fenceExpiredLocalForOverflow(ctx, count)
	if err != nil {
		return err
	}
	if !ready || count <= c.possibleSupply() {
		c.device.forget(c.state.Owner)
		return nil
	}
	l := &lease{Name: "yieldd-bootstrap-" + uuid.NewString(), Created: time.Now().UTC()}
	slot, local := 0, false
	if c.state.Config.DeviceID != "" {
		slot, local = c.device.claim(c.state.Owner, l.Name)
	}
	if local {
		l.Local = &localLease{DeviceID: c.state.Config.DeviceID, Slot: slot, Phase: localOffered, Expires: time.Now().UTC().Add(offerLifetime)}
	} else if c.waitForPlacement(countsAgree) {
		return nil
	}
	a := &assignment{coordinator: c}
	if err := a.replace(l); err != nil {
		return err
	}
	if local {
		c.logger.Info("Local offer created", "runner", l.Name, "device", c.state.Config.DeviceID, "slot", slot, "accept_timeout", offerLifetime)
		return nil
	}
	if err := a.provisionHosted(ctx); err != nil {
		return err
	}
	c.device.redrive(c.state.Owner)
	return nil
}

func (local *localLease) awaitingStart() bool {
	return local != nil && local.Phase == localIssued && !local.JobStarted && !local.JobCompleted && !local.Fenced
}

func (l *lease) needsFence() bool {
	return !l.CleanupIntent && l.Local.awaitingStart() && (l.Local.expired() || l.Local.FenceIntent)
}

func (c *coordinator) fenceExpiredLocalForOverflow(ctx context.Context, demand int) (bool, error) {
	for _, name := range c.names() {
		if ctx.Err() == context.Canceled || demand <= c.supplyCount() || demand > c.possibleSupply() {
			break
		}
		l := c.state.Leases[name]
		if !l.needsFence() || time.Now().Before(c.fenceRetryAt[name]) {
			continue
		}
		if c.fenceAttempted {
			c.fenceContinuation, c.refreshDemand = true, true
			c.device.redrive(c.state.Owner)
			return false, nil
		}
		if ctx.Err() != nil {
			break
		}
		c.fenceAttempted = true
		delete(c.fenceRetryAt, name)
		a := c.assigned(name)
		// Persist FenceIntent before RemoveRunner so a lost response cannot allow a delayed JobStarted to reauthorize a deleted runner.
		beforeRemove := func() error {
			if l.Local.FenceIntent {
				return nil
			}
			intent := *l.Local
			intent.FenceIntent = true
			if err := a.saveLocal(&intent); err != nil {
				return err
			}
			delete(c.busyConfirmedAt, name)
			l = c.state.Leases[name]
			return nil
		}
		busy, err := a.removeRunnerIfIdle(ctx, l.RunnerID, beforeRemove, "fence expired local runner")
		if err != nil {
			if isJournalWrite(err) {
				return false, err
			}
			if ctx.Err() == context.Canceled {
				return false, ctx.Err()
			}
			var sdkErr *sdkError
			if errors.As(err, &sdkErr) || transientFailure(err) {
				delay := c.scheduleFenceRetry(name)
				c.logger.Warn("Failed to fence expired local runner before overflow; retrying", "runner", name, "retry_delay", delay, "error", err)
				continue
			}
			return false, err
		}
		if busy {
			delete(c.fenceDelay, name)
			continue
		}
		next := *l.Local
		next.Fenced, next.FenceIntent = true, false
		if err := a.saveLocal(&next); err != nil {
			return false, err
		}
		delete(c.busyConfirmedAt, name)
		delete(c.fenceDelay, name)
		c.logger.Warn("Expired unstarted local runner fenced before overflow", "runner", name, "device", l.Local.DeviceID)
	}
	if err := ctx.Err(); err != nil {
		if err == context.DeadlineExceeded {
			if len(c.fenceRetryAt) == 0 {
				c.demandRetryAt = time.Now().Add(cleanupRetryDelay)
			}
			return false, nil
		}
		return false, err
	}
	return demand <= c.supplyCount() || demand > c.possibleSupply(), nil
}

func (c *coordinator) scheduleFenceRetry(name string) time.Duration {
	if c.fenceRetryAt == nil {
		c.fenceRetryAt = make(map[string]time.Time)
	}
	if c.fenceDelay == nil {
		c.fenceDelay = make(map[string]time.Duration)
	}
	delay := nextRetryDelay(c.fenceDelay[name])
	c.fenceDelay[name] = delay
	c.fenceRetryAt[name] = time.Now().Add(delay)
	return delay
}

func (c *coordinator) readPlacementDemand(ctx context.Context) (int, error) {
	if time.Now().Before(c.demandRetryAt) {
		return 0, nil
	}
	set, err := c.runners.GetRunnerScaleSetByID(ctx, c.state.ScaleSetID)
	if err != nil {
		if ctx.Err() == context.Canceled {
			return 0, ctx.Err()
		}
		c.demandRetryAt = time.Now().Add(cleanupRetryDelay)
		c.device.forget(c.state.Owner)
		c.logger.Warn("Demand refresh failed; retrying before provisioning", "error", &sdkError{"refresh demand", err}, "retry_delay", cleanupRetryDelay)
		return 0, nil
	}
	if set == nil || set.ID != c.state.ScaleSetID || set.Statistics == nil || set.Statistics.TotalAssignedJobs < 0 {
		return 0, errors.New("invalid scale set statistics after cleanup")
	}
	c.demandRetryAt = time.Time{}
	return set.Statistics.TotalAssignedJobs, nil
}

func (c *coordinator) nextHostedCleanup() *assignment {
	var first *assignment
	for _, name := range c.names() {
		l := c.state.Leases[name]
		if l.Local != nil || !l.CleanupIntent || time.Now().Before(c.cleanupRetry[name].until) {
			continue
		}
		if first == nil || c.cleanupRetry[name].until.Before(c.cleanupRetry[first.lease.Name].until) {
			first = c.assigned(name)
		}
	}
	return first
}

type bootstrapRunResult struct {
	observed time.Time
	run      *workflowRun
	err      error
}

func (c *coordinator) lookupBootstrapRuns(ctx context.Context, previous map[string]*bootstrapRunResult) map[string]*bootstrapRunResult {
	runs := make(map[string]*bootstrapRunResult)
	api := c.bootstrap
	var pending sync.WaitGroup
	for name, l := range c.state.Leases {
		if l.Local != nil || l.CleanupIntent || l.RunID == 0 {
			continue
		}
		if cached := previous[name]; cached != nil && cached.err == nil && cached.run != nil &&
			cached.run.ID == l.RunID && cached.run.Status != "completed" && time.Since(cached.observed) < cleanupRetryDelay {
			runs[name] = cached
			continue
		}
		id, result := l.RunID, &bootstrapRunResult{}
		runs[name] = result
		pending.Go(func() {
			result.run, result.err = api.getRun(ctx, id)
			result.observed = time.Now()
		})
	}
	pending.Wait()
	return runs
}

func (a *assignment) generateRegistration(ctx context.Context) (*scaleset.RunnerScaleSetJitRunnerConfig, error) {
	l := a.lease
	generated, err := a.runners.GenerateJitRunnerConfig(ctx, &scaleset.RunnerScaleSetJitRunnerSetting{Name: l.Name, WorkFolder: "_work"}, a.state.ScaleSetID)
	if err != nil {
		return nil, fmt.Errorf("registration interrupted for %s; cleanup required: %w", l.Name, &sdkError{"register runner", err})
	}
	if generated == nil || generated.Runner == nil || generated.Runner.ID <= 0 || generated.Runner.Name != l.Name || generated.Runner.RunnerScaleSetID != a.state.ScaleSetID || generated.EncodedJITConfig == "" {
		return nil, errors.New("invalid JIT response; assignment retained for cleanup")
	}
	return generated, nil
}

func (a *assignment) recoveryTarget() string {
	return a.state.Config.Repository + "/" + a.state.Config.platform() + "/" + a.lease.Name
}

func (a *assignment) provisionHosted(ctx context.Context) error {
	if a.state.Config.LocalOnly {
		return errors.New("local-only queues cannot dispatch fallback runners")
	}
	if a.fallbackCount() == 1 && time.Since(a.lastHostedFailure) >= a.hostedBackoffDelay+hostedMaximumBackoffDelay {
		a.hostedBackoffDelay = 0
	}
	l := a.lease
	generated, err := a.generateRegistration(ctx)
	if err != nil {
		return err
	}
	if err := a.bootstrap.putSecret(ctx, l.secretName(), generated.EncodedJITConfig); err != nil {
		return fmt.Errorf("store bootstrap credential: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	next := *l
	next.RunnerID, next.DispatchIntent = generated.Runner.ID, true
	if err := a.replace(&next); err != nil {
		// Rename may have published intent before directory sync failed.
		return errors.Join(err, a.beginCleanup(""))
	}
	if err := ctx.Err(); err != nil {
		// The durable save can outlast the deadline; keep cleanup intent recorded.
		return errors.Join(err, a.beginCleanup(""))
	}
	l = a.lease
	runID, err := a.bootstrap.dispatch(ctx, l, a.state.Config.Fallback)
	if err != nil {
		var notSent *requestNotSent
		if errors.As(err, &notSent) {
			return errors.Join(err, a.beginCleanup(""))
		}
		if dispatchRejected(err) {
			if a.state.Config.DeviceID != "" {
				conclusion := "rejected"
				var limited *rateLimitError
				if errors.As(err, &limited) {
					conclusion = "rate_limited"
					if limited.retryAt.After(a.hostedRateLimitUntil) {
						a.hostedRateLimitUntil = limited.retryAt
					}
				}
				if saveErr := a.beginCleanup(conclusion); saveErr != nil {
					return errors.Join(err, saveErr)
				}
				a.logger.Error("Hosted dispatch rejected", "runner", l.Name, "error", err)
				if _, cleanupErr := a.finishCleanup(ctx, false); cleanupErr != nil {
					return errors.Join(err, cleanupErr)
				}
				return nil
			}
			rejectedErr := fmt.Errorf("bootstrap dispatch rejected; restart or use --recover %s to clean up: %w", a.recoveryTarget(), err)
			a.paused = rejectedErr
			return errors.Join(rejectedErr, a.beginCleanup("rejected"))
		}
		return fmt.Errorf("dispatch outcome is uncertain; restart to reconcile, not redispatch: %w", err)
	}
	next = *a.lease
	next.RunID = runID
	if err := a.replace(&next); err != nil {
		return fmt.Errorf("record dispatched bootstrap: %w", err)
	}
	a.logger.Info("Bootstrap dispatched", "runner", l.Name, "run", runID, "infrastructure", a.state.Config.Infrastructure)
	return nil
}

func (a *assignment) reconcile(ctx context.Context, recoverOnly bool) (bool, error) {
	return a.reconcileWithRun(ctx, recoverOnly, nil, nil)
}

func (a *assignment) reconcileWithRun(ctx context.Context, recoverOnly bool, observed *bootstrapRunResult, liveDemand *int) (bool, error) {
	l := a.lease
	if l == nil {
		return true, nil
	}
	if l.CleanupIntent {
		return a.finishCleanup(ctx, recoverOnly)
	}
	if l.Local != nil {
		return a.reconcileLocal(ctx, recoverOnly, liveDemand)
	}
	if !l.DispatchIntent {
		return a.retireLease(ctx, "", recoverOnly)
	}
	var run *workflowRun
	var err error
	if l.RunID == 0 {
		run, err = a.bootstrap.findRun(ctx, l)
		if err != nil {
			return false, statusReadError(err)
		}
		if run == nil {
			return false, fmt.Errorf("dispatch for %s is still unconfirmed; intent retained, retry reconciliation later without redispatching", l.Name)
		}
	} else {
		if observed != nil {
			run, err = observed.run, observed.err
		} else {
			run, err = a.bootstrap.getRun(ctx, l.RunID)
		}
		var missing *missingWorkflowRun
		if errors.As(err, &missing) {
			return a.recoverMissingRun(ctx, recoverOnly)
		}
		if err != nil {
			return false, statusReadError(err)
		}
		if run == nil || run.ID != l.RunID {
			return false, identityMismatch(l, run)
		}
	}
	if l.RunID == 0 {
		next := *l
		next.RunID = run.ID
		if err := a.replace(&next); err != nil {
			return false, err
		}
		l = a.lease
	}
	if run.Status != "completed" && !recoverOnly {
		return false, nil
	}
	if run.Status != "completed" {
		if err := a.bootstrap.cancelRun(ctx, l.RunID); err == nil {
			a.logger.Info("Bootstrap cancellation requested; waiting for terminal state", "run", l.RunID)
			return false, nil
		} else if !hasHTTPStatus(err, 409) {
			return false, fmt.Errorf("cancel bootstrap: %w", err)
		}
		if run, err = a.bootstrap.getRun(ctx, l.RunID); err != nil {
			return false, fmt.Errorf("recheck bootstrap after cancellation conflict: %w", err)
		}
		if run == nil || run.ID != l.RunID {
			return false, identityMismatch(l, run)
		}
		if run.Status != "completed" {
			return false, nil
		}
	}
	return a.retireLease(ctx, run.Conclusion, recoverOnly)
}

func (a *assignment) recoverMissingRun(ctx context.Context, recoverOnly bool) (bool, error) {
	runner, err := a.runners.GetRunnerByName(ctx, a.lease.Name)
	if err != nil {
		return false, &sdkError{"check runner for missing workflow", err}
	}
	if runner != nil {
		return false, fmt.Errorf("workflow is unavailable but its runner is still registered; restore workflow access or confirm termination and remove the registration before retrying --recover %s", a.recoveryTarget())
	}
	return a.retireLease(ctx, "unknown", recoverOnly)
}

func (a *assignment) retireLease(ctx context.Context, conclusion string, recoverOnly bool) (bool, error) {
	if err := a.beginCleanup(conclusion); err != nil {
		return false, err
	}
	return a.finishCleanup(ctx, recoverOnly)
}

func (a *assignment) beginCleanup(conclusion string) error {
	l := a.lease
	if l.CleanupIntent {
		return nil
	}
	nextLease := *l
	nextLease.CleanupIntent, nextLease.Conclusion = true, conclusion
	if err := a.replace(&nextLease); err != nil {
		if l.Local == nil && isJournalWrite(err) {
			// The first journal error stops this queue until reload persists the intent.
			a.pendingCleanupIntent = &nextLease
		}
		return fmt.Errorf("persist cleanup intent: %w", err)
	}
	return nil
}

func retryableCleanupFailure(err error) bool {
	var sdkErr *sdkError
	return !isJournalWrite(err) && !onlyCancellation(err) && (transientFailure(err) || errors.As(err, &sdkErr))
}

func (c *coordinator) applyHostedCleanupOutcome(l *lease) error {
	if c.state.Config.DeviceID != "" && l.terminalHostedFault() {
		c.hostedDisabled = true
		return nil
	}
	if l.RunID == 0 && l.Conclusion != "rate_limited" {
		return nil
	}
	if l.Conclusion == "success" {
		c.hostedBackoffDelay = 0
		c.hostedBackoffUntil = time.Time{}
		return nil
	}
	if c.state.Config.DeviceID == "" {
		return fmt.Errorf("bootstrap workflow %d for %s concluded %s; fix the bootstrap workflow or runner configuration before restarting", l.RunID, l.Name, l.Conclusion)
	}
	now := time.Now()
	c.lastHostedFailure = now
	c.hostedBackoffDelay = nextBackoff(c.hostedBackoffDelay, cleanupRetryDelay, hostedMaximumBackoffDelay)
	if l.Conclusion == "rate_limited" {
		c.hostedBackoffDelay = max(c.hostedBackoffDelay, time.Minute)
	}
	c.hostedBackoffUntil = now.Add(c.hostedBackoffDelay)
	c.logger.Warn("Bootstrap concluded unsuccessfully; backing off hosted provisioning", "runner", l.Name, "run", l.RunID, "conclusion", l.Conclusion, "retry_delay", time.Until(c.hostedRetryAt()))
	return nil
}

func (a *assignment) finishCleanup(ctx context.Context, recoverOnly bool) (bool, error) {
	l := a.lease
	if l.Local == nil && a.deferHostedCleanup {
		return false, nil
	}
	// Record permanent hosted disablement before cleanup can remove the lease from disk,
	// so a post-rename directory-sync failure during deletion cannot re-enable dispatch on reload.
	if !recoverOnly && a.state.Config.DeviceID != "" && l.terminalHostedFault() && !a.hostedDisabled {
		a.hostedDisabled = true
		a.logger.Error("Hosted provisioning disabled. Fix the bootstrap configuration and restart to resume hosted provisioning", "runner", l.Name, "run", l.RunID, "conclusion", l.Conclusion)
	}
	if l.Local == nil && !recoverOnly {
		a.pendingHostedCleanup = l
	}
	if err := a.cleanup(ctx); err != nil {
		if !isJournalWrite(err) {
			a.pendingHostedCleanup = nil
		}
		if !recoverOnly && a.state.Config.DeviceID != "" && (l.terminalHostedFault() || l.Conclusion == "rate_limited") && retryableCleanupFailure(err) {
			a.scheduleCleanupRetry(l.Name)
			var limited *rateLimitError
			if errors.As(err, &limited) {
				retry := a.cleanupRetry[l.Name]
				if limited.retryAt.After(retry.until) {
					retry.until = limited.retryAt
					a.cleanupRetry[l.Name] = retry
				}
				if limited.retryAt.After(a.hostedRateLimitUntil) {
					a.hostedRateLimitUntil = limited.retryAt
				}
			}
			a.logger.Warn("Hosted cleanup retained for retry", "runner", l.Name, "error", err)
			return false, nil
		}
		if l.Local == nil && a.hasActiveLocal() && !isJournalWrite(err) {
			a.setCleanupRetry(l.Name, cleanupRetryDelay)
		}
		return false, err
	}
	a.pendingHostedCleanup = nil
	delete(a.cleanupRetry, l.Name)
	if l.Local != nil {
		a.logger.Info("Local runner cleaned up", "runner", l.Name, "device", l.Local.DeviceID)
		return true, nil
	}
	a.logger.Info("Bootstrap cleaned up", "runner", l.Name, "run", l.RunID, "conclusion", l.Conclusion)
	if recoverOnly {
		return true, nil
	}
	if a.state.Config.DeviceID != "" && l.terminalHostedFault() {
		a.device.redrive(a.state.Owner)
	}
	return true, a.applyHostedCleanupOutcome(l)
}

func (a *assignment) removeRunnerIfIdle(ctx context.Context, runnerID int, beforeRemove func() error, sdkOp string) (bool, error) {
	busy, err := a.bootstrap.runnerBusy(ctx, a.state.Config.Repository, runnerID)
	if err != nil {
		return false, err
	}
	if busy {
		return true, a.promoteToStarted()
	}
	if beforeRemove != nil {
		if err := beforeRemove(); err != nil {
			return false, err
		}
	}
	if err := a.runners.RemoveRunner(ctx, int64(runnerID)); err != nil && !errors.Is(err, scaleset.RunnerNotFoundError) {
		if errors.Is(err, scaleset.JobStillRunningError) {
			return true, a.promoteToStarted()
		}
		return false, &sdkError{sdkOp, err}
	}
	return false, nil
}

func (a *assignment) cleanup(ctx context.Context) error {
	l := a.lease
	if !l.CleanupIntent {
		return errors.New("cleanup requires a persisted cleanup intent")
	}
	runner, err := a.runners.GetRunnerByName(ctx, l.Name)
	if err != nil {
		return &sdkError{"find runner for cleanup", err}
	}
	if runner != nil {
		if runner.Name != l.Name || runner.RunnerScaleSetID != a.state.ScaleSetID || (l.RunnerID != 0 && runner.ID != l.RunnerID) {
			return errors.New("runner identity does not match its lease; cleanup refused")
		}
		busy, err := a.removeRunnerIfIdle(ctx, runner.ID, nil, "remove runner")
		if err != nil {
			return err
		}
		if busy {
			return runnerStillBusy
		}
	}
	if l.Local == nil {
		if err := a.bootstrap.deleteSecret(ctx, l.secretName()); err != nil {
			return err
		}
	}
	if err := a.replace(nil); err != nil {
		return err
	}
	delete(a.reportedLocalHold, l.Name)
	if l.Local == nil || runner != nil || l.Local.Phase == localIssued || l.Local.Phase == localAccepted {
		a.refreshDemand = true
	}
	return nil
}

func (a *assignment) promoteToStarted() error {
	if a.lease != nil && a.lease.Local != nil && a.lease.Local.Phase == localIssued && (!a.lease.Local.JobStarted || a.lease.Local.FenceIntent) && !a.lease.Local.Fenced {
		next := *a.lease.Local
		next.JobStarted, next.FenceIntent = true, false
		return a.saveLocal(&next)
	}
	return nil
}
