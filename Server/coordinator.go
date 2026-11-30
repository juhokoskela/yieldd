package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"slices"
	"strings"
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
	pendingCleanupIntent   map[string]string
	pendingHostedCleanup   *hostedCleanupOutcome
}

type hostedCleanupOutcome struct {
	name       string
	runID      int64
	conclusion string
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
	for name, retry := range previous.cleanupRetry {
		if l := c.state.Leases[name]; l != nil && l.CleanupIntent {
			if c.cleanupRetry == nil {
				c.cleanupRetry = make(map[string]leaseRetry)
			}
			c.cleanupRetry[name] = retry
		}
	}
	if pending := previous.pendingHostedCleanup; pending != nil && c.state.Leases[pending.name] == nil {
		if err := c.applyHostedCleanupOutcome(pending); err != nil && (c.paused == nil || c.verificationPaused()) {
			c.paused = err
			c.unverifiedRunners = nil
			c.verificationRetryAt, c.verificationRetryDelay = time.Time{}, 0
		}
	}
}

func (c *coordinator) verificationPaused() bool {
	return retryableBootstrapVerification(c.paused)
}

func (c *coordinator) fallbackFull() bool {
	return c.fallbackCount() >= c.maxFallbackRunners
}

func (c *coordinator) fallbackCount() int {
	count := 0
	for _, l := range c.state.Leases {
		if l.Local == nil {
			count++
		}
	}
	return count
}

func (c *coordinator) hasPendingOffer() bool {
	for _, l := range c.state.Leases {
		if l.Local != nil && !l.CleanupIntent && l.Local.Phase != localIssued {
			return true
		}
	}
	return false
}

func (c *coordinator) hasActiveLocal() bool {
	for _, l := range c.state.Leases {
		if l.Local != nil && (l.Local.Phase == localIssued || l.Local.Phase == localAccepted) {
			return true
		}
	}
	return false
}

func (l *lease) countsAsSupply() bool {
	if l == nil {
		return false
	}
	if l.CleanupIntent {
		// Until completion or fencing is confirmed, an issued runner may account
		// for one assigned job even if its start event has not arrived yet.
		return l.Local != nil && l.Local.Phase == localIssued && !l.Local.JobCompleted && !l.Local.Fenced
	}
	if local := l.Local; local != nil && local.Phase == localIssued {
		return !local.retired()
	}
	return true
}

func (c *coordinator) supplyCount() int {
	count := 0
	for _, l := range c.state.Leases {
		if l.countsAsSupply() {
			count++
		}
	}
	return count
}

func (l *lease) terminalHostedFault() bool {
	return l.Local == nil && (l.Conclusion == "rejected" || (l.Conclusion == "startup_failure" && l.RunID != 0))
}

func (c *coordinator) hostedBlocked() bool {
	for _, l := range c.state.Leases {
		if l.CleanupIntent && (l.terminalHostedFault() || l.Conclusion == "rate_limited") {
			return true
		}
	}
	// Only a new reconciliation consumes the cooldown and confirms current demand.
	return c.hostedDisabled || c.hostedBackoffActive() || c.fallbackFull()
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

func (c *coordinator) hostedBackoffActive() bool {
	return !c.hostedRetryAt().IsZero()
}

type leaseRetry struct {
	until time.Time
	delay time.Duration
}

func nextRetryDelay(previous time.Duration) time.Duration {
	return min(max(cleanupRetryDelay, previous*2), verificationMaximumRetryDelay)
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
	if c.refreshDemand {
		return true
	}
	for _, l := range c.state.Leases {
		if l.CleanupIntent && l.Local != nil && l.Local.Phase == localIssued {
			return true
		}
	}
	return false
}

func (c *coordinator) assigned(name string) *assignment {
	return &assignment{coordinator: c, lease: c.state.Leases[name]}
}

func (c *coordinator) names() []string {
	return slices.Sorted(maps.Keys(c.state.Leases))
}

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
				continue
			}
			count--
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
		// Started jobs and dispatched or uncertain bootstraps must be reconciled,
		// not stopped solely because the aggregate demand count decreased.
		count--
	}
	retire := make(map[string]bool)
	// Keep issued idle workers before offers or undispatched provisioning.
	// Unconfirmed starts constrain new placements, but cannot revoke issued credentials.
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
		delete(a.pendingCleanupIntent, a.lease.Name)
		delete(a.cleanupRetry, a.lease.Name)
		delete(a.fenceDelay, a.lease.Name)
	}

	*a.state = next
	a.lease = nextLease
	a.device.update(a.state)
	return nil
}

func (c *coordinator) recordStart(job *scaleset.JobStarted) error {
	return c.assigned(job.RunnerName).recordLocalJob(job.RunnerID, job.WorkflowRunID, jobStarted)
}

func (c *coordinator) HandleJobStarted(_ context.Context, job *scaleset.JobStarted) error {
	if err := c.recordStart(job); err != nil {
		return err
	}
	c.logger.Info("Job started", "runner", job.RunnerName, "workflow_run", job.WorkflowRunID)
	return nil
}

func (c *coordinator) recordCompletion(job *scaleset.JobCompleted) error {
	event := jobUnsuccessful
	if strings.EqualFold(job.Result, "succeeded") || strings.EqualFold(job.Result, "success") {
		event = jobSucceeded
	}
	return c.assigned(job.RunnerName).recordLocalJob(job.RunnerID, job.WorkflowRunID, event)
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
		// Stop provisioning, not renewal or completion of already issued siblings.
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
		c.hostedRateLimitUntil = time.Time{}
		c.refreshDemand = true
		c.hostedBackoffUntil = time.Time{}
	}
}

func (c *coordinator) reconcileAndProvision(ctx context.Context, count int) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	c.expireHostedBackoff()
	c.fenceAttempted = false
	previousRuns := c.priorRuns
	c.priorRuns = nil
	c.fenceContinuation = false
	if count == 0 {
		c.refreshOnPlacement = false
		c.device.forget(c.state.Owner)
	}
	if c.fallbackCount() != 0 && !c.device.canClaim(c.state.Owner) {
		c.device.setVerifying(c.state.Owner, true)
		defer c.device.setVerifying(c.state.Owner, false)
	}
	if a := c.nextHostedCleanup(); a != nil {
		done, err := a.finishCleanup(ctx, false)
		if err == nil && done && c.paused != nil && !c.verificationPaused() && !c.hasActiveLocal() && len(c.state.Leases) == 0 {
			return c.paused
		}
		if c.nextHostedCleanup() != nil || (err == nil && (!done || count > 0 && !c.demandUnavailable)) {
			c.device.redrive(c.state.Owner)
		}
		return err
	}
	completed := false
	hostedCleanupAttempted, hostedCleanupCompleted := false, false
	hostedProvisioned := false
	verificationPending := false
	retryLater := c.verificationPaused() && time.Now().Before(c.verificationRetryAt)
	var unverifiedRunners []string
	var failures []error
	listenerCount := count
	if count == 0 || c.demandUnavailable || c.paused != nil {
		c.demandRetryAt = time.Time{}
	}
	// A full hosted-only queue can observe and clean up its existing runs
	// without a separate demand read. Cleanup wakes it when capacity returns.
	fullHosted := c.state.Config.DeviceID == "" && c.fallbackFull()
	demandRefreshed := false
	if count > 0 && !fullHosted && !c.demandUnavailable && c.paused == nil && (c.needsDemandRefresh() || !c.demandRetryAt.IsZero()) {
		var err error
		count, err = c.readPlacementDemand(ctx)
		if err != nil {
			return err
		}
		if ctx.Err() == context.DeadlineExceeded && !c.demandRetryAt.IsZero() {
			return nil
		}
		if c.demandRetryAt.IsZero() {
			demandRefreshed = true
			// Reconciliation can retire a surplus offer and finish before placement.
			if count != listenerCount {
				c.refreshOnPlacement = true
			}
		}
	}
	var surplus map[string]bool
	if !c.demandUnavailable && c.demandRetryAt.IsZero() && (c.paused == nil || count == 0) {
		surplus = c.surplusAssignments(count, false)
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
			// The reads used the full callback budget. Preserve their errors
			// without starting any writes on the expired context.
			for _, name := range c.names() {
				if result := runs[name]; result != nil && result.err != nil {
					unverifiedRunners = append(unverifiedRunners, name)
					var missing *missingWorkflowRun
					if errors.As(result.err, &missing) {
						// Absence needs a runner lookup on a fresh context.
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
	// Verify dispatched identities first, then reconcile cleanup obligations before offers
	// so placement uses the latest known supply regardless of UUID order.
	names := c.names()
	reconcilePriority := func(name string) int {
		l := c.state.Leases[name]
		if l.DispatchIntent {
			return 0
		}
		if l.CleanupIntent {
			return 1
		}
		return 2
	}
	slices.SortStableFunc(names, func(a, b string) int {
		return reconcilePriority(a) - reconcilePriority(b)
	})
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
		if surplus[name] && local != nil && local.Phase == localIssued {
			if err := a.retractExpiredLocal(); err != nil {
				return err
			}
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
		c.paused = nil
		c.verificationRetryAt, c.verificationRetryDelay = time.Time{}, 0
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
	// Never replace completed execution from the listener's cached demand.
	if completed {
		if listenerCount > 0 && c.needsDemandRefresh() {
			c.device.redrive(c.state.Owner)
		}
		return nil
	}
	if !c.demandRetryAt.IsZero() || fullHosted {
		return nil
	}
	// Verification may just have resumed. Recheck demand before allocating.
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
		// The listener can repeat a stale positive count on every empty poll.
		if count > 0 && countsAgree {
			c.refreshDemand = false
		}
		c.device.forget(c.state.Owner)
		return nil
	}
	// Registration runs on this queue's event loop. Offer the next worker only
	// after issuance so slow GitHub I/O cannot consume another offer's five seconds.
	if c.hasPendingOffer() || len(c.state.Leases) >= maximumLeases {
		return nil
	}
	c.device.setVerifying(c.state.Owner, false)
	localAvailable := c.state.Config.DeviceID != "" && c.device.canClaim(c.state.Owner)
	if !localAvailable && c.waitForPlacement(countsAgree) {
		return nil
	}
	if !demandRefreshed && (c.refreshDemand || c.refreshOnPlacement || c.supplyCount() < len(c.state.Leases)) {
		// Confirm real GitHub demand before provisioning replacement capacity
		// alongside an unacknowledged completed or expired local lease.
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
		c.refreshOnPlacement = false
		c.refreshDemand = true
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
	// Give device requests a turn before the next provisioning operation.
	c.device.redrive(c.state.Owner)
	return nil
}

func (local *localLease) awaitingStart() bool {
	return local != nil && local.Phase == localIssued && !local.JobStarted && !local.JobCompleted && !local.Fenced
}

func (l *lease) needsFence() bool {
	local := l.Local
	return !l.CleanupIntent && local.awaitingStart() && (local.expired() || local.FenceIntent)
}

func (c *coordinator) possibleSupply() int {
	total := 0
	for _, l := range c.state.Leases {
		if l.countsAsSupply() || l.needsFence() {
			total++
		}
	}
	return total
}

// Demand includes any offer already being converted. Fence only while its replacement
// could duplicate an existing runner and there is still an unmet job to place.
func (c *coordinator) fenceExpiredLocalForOverflow(ctx context.Context, demand int) (bool, error) {
	for _, name := range c.names() {
		if ctx.Err() == context.Canceled || demand <= c.supplyCount() || demand > c.possibleSupply() {
			break
		}
		l := c.state.Leases[name]
		if !l.needsFence() {
			continue
		}
		if time.Now().Before(c.fenceRetryAt[name]) {
			continue
		}
		if c.fenceAttempted {
			c.fenceContinuation = true
			c.refreshDemand = true
			c.device.redrive(c.state.Owner)
			return false, nil
		}
		if ctx.Err() != nil {
			break
		}
		c.fenceAttempted = true
		delete(c.fenceRetryAt, name)
		busy, err := c.bootstrap.runnerBusy(ctx, c.state.Config.Repository, l.RunnerID)
		if err != nil {
			if ctx.Err() == context.Canceled {
				return false, ctx.Err()
			}
			if transientFailure(err) {
				delay := c.scheduleFenceRetry(name)
				c.logger.Warn("Transient error checking expired local runner before overflow; retrying", "runner", name, "retry_delay", delay, "error", err)
				continue
			}
			return false, err
		}
		if busy {
			if err := c.assigned(name).promoteToStarted(); err != nil {
				return false, err
			}
			delete(c.fenceDelay, name)
			continue
		}
		if !l.Local.FenceIntent {
			// Persist pending fence intent before RemoveRunner so a lost response cannot
			// allow a delayed JobStarted event to reauthorize a deleted runner.
			intent := *l.Local
			intent.FenceIntent = true
			if err := c.assigned(name).saveLocal(&intent); err != nil {
				return false, err
			}
			delete(c.busyConfirmedAt, name)
			l = c.state.Leases[name]
		}
		if err := c.runners.RemoveRunner(ctx, int64(l.RunnerID)); err != nil && !errors.Is(err, scaleset.RunnerNotFoundError) {
			if errors.Is(err, scaleset.JobStillRunningError) {
				if saveErr := c.assigned(name).promoteToStarted(); saveErr != nil {
					return false, saveErr
				}
				delete(c.fenceDelay, name)
				continue
			}
			if ctx.Err() == context.Canceled {
				return false, ctx.Err()
			}
			// Scale Set SDK HTTP errors (including 5xx) are untyped errors; retry this runner
			// instead of permanently pausing the queue while local siblings are active.
			delay := c.scheduleFenceRetry(name)
			c.logger.Warn("Failed to fence expired local runner before overflow; retrying", "runner", name, "retry_delay", delay, "error", &sdkError{"fence expired local runner", err})
			continue
		}
		next := *l.Local
		next.Fenced = true
		next.FenceIntent = false
		if err := c.assigned(name).saveLocal(&next); err != nil {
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

// A failed read cannot authorize a new runner. Keep the queue available for
// issued devices and let its timer retry even without another listener callback.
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
		// The queue has at most 16 leases. Only immutable status reads run
		// concurrently; the owner waits before validating or changing any lease.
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

// Called only for a newly journaled hosted assignment or an unissued local offer
// just converted to hosted. Reconciliation cleans up interrupted attempts.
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
		// The durable save can outlast the deadline. No dispatch was attempted.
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
				_, cleanupErr := a.finishCleanup(ctx, false)
				if cleanupErr != nil {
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
		if err := a.beginCleanup(""); err != nil {
			return false, err
		}
		return a.finishCleanup(ctx, recoverOnly)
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
		err := a.bootstrap.cancelRun(ctx, l.RunID)
		if err == nil {
			a.logger.Info("Bootstrap cancellation requested; waiting for terminal state", "run", l.RunID)
			return false, nil
		}
		if !hasHTTPStatus(err, 409) {
			return false, fmt.Errorf("cancel bootstrap: %w", err)
		}
		run, err = a.bootstrap.getRun(ctx, l.RunID)
		if err != nil {
			return false, fmt.Errorf("recheck bootstrap after cancellation conflict: %w", err)
		}
		if run == nil || run.ID != l.RunID {
			return false, identityMismatch(l, run)
		}
		if run.Status != "completed" {
			return false, nil
		}
	}
	if err := a.beginCleanup(run.Conclusion); err != nil {
		return false, err
	}
	return a.finishCleanup(ctx, recoverOnly)
}

func (a *assignment) recoverMissingRun(ctx context.Context, recoverOnly bool) (bool, error) {
	runner, err := a.runners.GetRunnerByName(ctx, a.lease.Name)
	if err != nil {
		return false, &sdkError{"check runner for missing workflow", err}
	}
	if runner != nil {
		return false, fmt.Errorf("workflow is unavailable but its runner is still registered; restore workflow access or confirm termination and remove the registration before retrying --recover %s", a.recoveryTarget())
	}
	if err := a.beginCleanup("unknown"); err != nil {
		return false, err
	}
	return a.finishCleanup(ctx, recoverOnly)
}

func (a *assignment) beginCleanup(conclusion string) error {
	l := a.lease
	if l.CleanupIntent {
		return nil
	}
	if l.Local == nil {
		if a.pendingCleanupIntent == nil {
			a.pendingCleanupIntent = make(map[string]string)
		}
		a.pendingCleanupIntent[l.Name] = conclusion
	}
	nextLease := *l
	nextLease.CleanupIntent = true
	nextLease.Conclusion = conclusion
	if err := a.replace(&nextLease); err != nil {
		return fmt.Errorf("persist cleanup intent: %w", err)
	}
	delete(a.pendingCleanupIntent, l.Name)
	return nil
}

func retryableCleanupFailure(err error) bool {
	var sdkErr *sdkError
	return !isJournalWrite(err) && !onlyCancellation(err) && (transientFailure(err) || errors.As(err, &sdkErr))
}

func (c *coordinator) applyHostedCleanupOutcome(o *hostedCleanupOutcome) error {
	if c.state.Config.DeviceID != "" && (o.conclusion == "rejected" || (o.conclusion == "startup_failure" && o.runID != 0)) {
		c.hostedDisabled = true
		return nil
	}
	if o.runID == 0 && o.conclusion != "rate_limited" {
		return nil
	}
	if o.conclusion == "success" {
		c.hostedBackoffDelay = 0
		c.hostedBackoffUntil = time.Time{}
		return nil
	}
	if c.state.Config.DeviceID == "" {
		return fmt.Errorf("bootstrap workflow %d for %s concluded %s; fix the bootstrap workflow or runner configuration before restarting", o.runID, o.name, o.conclusion)
	}
	now := time.Now()
	c.lastHostedFailure = now
	c.hostedBackoffDelay = min(max(cleanupRetryDelay, c.hostedBackoffDelay*2), hostedMaximumBackoffDelay)
	if o.conclusion == "rate_limited" {
		c.hostedBackoffDelay = max(c.hostedBackoffDelay, time.Minute)
	}
	c.hostedBackoffUntil = now.Add(c.hostedBackoffDelay)
	c.logger.Warn("Bootstrap concluded unsuccessfully; backing off hosted provisioning", "runner", o.name, "run", o.runID, "conclusion", o.conclusion, "retry_delay", time.Until(c.hostedRetryAt()))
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
	var pending *hostedCleanupOutcome
	if l.Local == nil && !recoverOnly {
		pending = &hostedCleanupOutcome{name: l.Name, runID: l.RunID, conclusion: l.Conclusion}
		a.pendingHostedCleanup = pending
	}
	if err := a.cleanup(ctx); err != nil {
		if !isJournalWrite(err) {
			a.pendingHostedCleanup = nil
		}
		// An issued sibling keeps this queue serving after a cleanup failure.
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
	} else {
		a.logger.Info("Bootstrap cleaned up", "runner", l.Name, "run", l.RunID, "conclusion", l.Conclusion)
	}
	if !recoverOnly && a.state.Config.DeviceID != "" && l.terminalHostedFault() {
		a.device.redrive(a.state.Owner)
		return true, nil
	}
	if pending != nil {
		if err := a.applyHostedCleanupOutcome(pending); err != nil {
			return true, err
		}
	}
	return true, nil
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
		busy, err := a.bootstrap.runnerBusy(ctx, a.state.Config.Repository, runner.ID)
		if err != nil {
			return err
		}
		if busy {
			if saveErr := a.promoteToStarted(); saveErr != nil {
				return saveErr
			}
			return runnerStillBusy
		}
		if err := a.runners.RemoveRunner(ctx, int64(runner.ID)); err != nil && !errors.Is(err, scaleset.RunnerNotFoundError) {
			if errors.Is(err, scaleset.JobStillRunningError) {
				if saveErr := a.promoteToStarted(); saveErr != nil {
					return saveErr
				}
				return runnerStillBusy
			}
			return &sdkError{"remove runner", err}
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
		next.JobStarted = true
		next.FenceIntent = false
		return a.saveLocal(&next)
	}
	return nil
}
