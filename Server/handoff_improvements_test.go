package main

import (
	"context"
	"errors"
	"net/http"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestExpiredUnstartedLocalLeaseFencesAndAllowsHostedOverflowOnConfirmedDemand(t *testing.T) {
	c, w, store, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	c.device.slots[0].availableUntil = time.Time{}
	singleLease(c.state).Local.Expires = time.Now().Add(-time.Minute)
	w.assignedJobs = 1

	if n, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 2 {
		t.Fatalf("expected quarantined local lease + hosted overflow, got count=%d err=%v", n, err)
	}
	if w.dispatched != 1 {
		t.Fatalf("expected 1 hosted overflow dispatch, got %d", w.dispatched)
	}
	if c.state.Leases[request.Runner] == nil || c.device.slots[0].owner != c.state.Owner {
		t.Fatal("local slot quarantine was lost during hosted overflow")
	}
	if !c.state.Leases[request.Runner].Local.Fenced {
		t.Fatal("expired unstarted local runner was not fenced before hosted overflow")
	}
	// Reloading journal with quarantined + hosted leases succeeds and preserves fenced state.
	reloaded, err := store.load(c.state.Config)
	if err != nil {
		t.Fatalf("journal reload failed: %v", err)
	}
	if !reloaded.Leases[request.Runner].Local.Fenced {
		t.Fatal("fenced flag did not survive journal reload")
	}
	// A delayed JobStarted event must NOT reauthorize the fenced runner.
	if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{
		RunnerName:    request.Runner,
		RunnerID:      c.state.Leases[request.Runner].RunnerID,
		WorkflowRunID: 55555,
	}); err != nil {
		t.Fatalf("delayed JobStarted errored: %v", err)
	}
	// A late renewal from the waking Mac is revoked immediately.
	auth, err := c.renewDevice(t.Context(), request)
	if err != nil || auth.Continue {
		t.Fatalf("fenced local runner renewed after delayed JobStarted: %+v %v", auth, err)
	}
}

func TestIdleBusyCheckDoesNotRearmFastPath(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	id := singleLease(c.state).RunnerID
	if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{
		RunnerName:    request.Runner,
		RunnerID:      id,
		WorkflowRunID: 12345,
	}); err != nil {
		t.Fatal(err)
	}
	// Expire the 2-minute fast path and report runner idle from GitHub.
	c.busyConfirmedAt[request.Runner] = time.Now().Add(-busyCheckInterval - time.Second)
	w.busy = false

	for attempt := 1; attempt <= 2; attempt++ {
		_, err := c.renewDevice(t.Context(), request)
		var devErr *deviceError
		if !errors.As(err, &devErr) || devErr.status != http.StatusServiceUnavailable {
			t.Fatalf("attempt %d: expected 503 for idle runner, got %v", attempt, err)
		}
	}

	// Subsequent authoritative busy response re-arms the 2-minute cache cleanly.
	busyCalls := 0
	c.bootstrap = busyCounter{w, &busyCalls}
	w.busy = true
	auth, err := c.renewDevice(t.Context(), request)
	if err != nil || !auth.Continue || busyCalls != 1 {
		t.Fatalf("expected busy renew to re-arm cache: auth=%+v err=%v calls=%d", auth, err, busyCalls)
	}
	auth, err = c.renewDevice(t.Context(), request)
	if err != nil || !auth.Continue || busyCalls != 1 {
		t.Fatalf("expected cached renew after busy confirmation: auth=%+v err=%v calls=%d", auth, err, busyCalls)
	}
}

func TestOfferConversionToHostedFencesExpiredUnstartedLocal(t *testing.T) {
	for _, busy := range []bool{false, true} {
		t.Run(map[bool]string{false: "idle", true: "busy"}[busy], func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			slot0 := issueLocal(t, c, 0, 1)
			// Create an offer on slot 1 (demand=2) while slot 0 is still active, then let slot 0 expire unstarted.
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
				t.Fatal(err)
			}
			offer1 := c.device.pollNow(1)
			if offer1 == nil {
				t.Fatal("expected offer on slot 1")
			}
			c.state.Leases[slot0.Runner].Local.Expires = time.Now().Add(-time.Minute)
			c.state.Leases[offer1.Runner].Local.Expires = time.Now().Add(-time.Second)
			w.busy = busy
			w.assignedJobs = 1

			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			if busy {
				if w.dispatched != 0 {
					t.Fatalf("busy local runner still triggered hosted dispatch: %d", w.dispatched)
				}
				if !c.state.Leases[slot0.Runner].Local.JobStarted {
					t.Fatal("busy local runner was not marked started during fence")
				}
			} else {
				if !c.state.Leases[slot0.Runner].Local.Fenced {
					t.Fatal("expired unstarted local runner was not fenced before offer-to-hosted conversion")
				}
				if w.dispatched != 1 {
					t.Fatalf("expected 1 hosted dispatch after fencing idle runner, got %d", w.dispatched)
				}
			}
		})
	}
}

func TestTransientFenceErrorRetriesWithoutPausingQueue(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	c.device.slots[0].availableUntil = time.Time{}
	singleLease(c.state).Local.Expires = time.Now().Add(-time.Minute)
	w.assignedJobs = 1

	c.bootstrap = failingBusyAPI{w, &apiError{status: 502}}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatalf("transient fence failure errored queue: %v", err)
	}
	if c.paused != nil || c.fenceRetryAt[request.Runner].IsZero() || w.dispatched != 0 {
		t.Fatalf("expected retryable backoff without queue pause: paused=%v retryAt=%v dispatched=%d", c.paused, c.fenceRetryAt[request.Runner], w.dispatched)
	}

	// Recover API and advance past retry window using an elapsed timestamp (matching production timer expiry).
	c.bootstrap = w
	c.fenceRetryAt[request.Runner] = time.Now().Add(-time.Second)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if c.paused != nil || w.dispatched != 1 || !c.state.Leases[request.Runner].Local.Fenced || !c.fenceRetryAt[request.Runner].IsZero() {
		t.Fatalf("expected fence + dispatch after transient recovery: paused=%v dispatched=%d fenced=%v retryAt=%v",
			c.paused, w.dispatched, c.state.Leases[request.Runner].Local.Fenced, c.fenceRetryAt[request.Runner])
	}
}

func TestExpiredOfferConversionDoesNotDispatchHostedWithZeroLiveDemand(t *testing.T) {
	t.Run("with_expired_sibling_skips_unnecessary_fencing", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		slot0 := issueLocal(t, c, 0, 1)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		offer1 := c.device.pollNow(1)
		if offer1 == nil {
			t.Fatal("expected offer on slot 1")
		}
		c.state.Leases[slot0.Runner].Local.Expires = time.Now().Add(-time.Minute)
		c.state.Leases[offer1.Runner].Local.Expires = time.Now().Add(-time.Second)
		w.busy = false
		w.assignedJobs = 0

		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if c.state.Leases[slot0.Runner].Local.Fenced {
			t.Fatal("should not fence sibling when live demand is 0")
		}
		if w.dispatched != 0 {
			t.Fatalf("expected 0 hosted dispatches when live scale-set demand is 0, got %d", w.dispatched)
		}
		if c.state.Leases[offer1.Runner] != nil {
			t.Fatal("expected expired offer retired when live demand is 0")
		}
	})

	t.Run("lone_expired_offer_at_zero_live_demand", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		singleLease(c.state).Local.Expires = time.Now().Add(-time.Second)
		w.assignedJobs = 0
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 0 {
			t.Fatalf("lone expired offer dispatched hosted runner at zero live demand: %d", w.dispatched)
		}
		if c.state.Leases[request.Runner] != nil {
			t.Fatal("expected lone expired offer retired at zero live demand")
		}
	})
}

func TestBusyCleanupEventOrderingsDoNotSpawnHosted(t *testing.T) {
	t.Run("complete_before_job_started", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		w.busy = true
		w.assignedJobs = 1
		if err := c.completeDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		if !c.state.Leases[request.Runner].Local.JobStarted {
			t.Fatal("expected busy completion to persist JobStarted")
		}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 0 {
			t.Fatalf("complete before JobStarted spawned hosted runner: %d", w.dispatched)
		}
	})

	t.Run("job_started_then_busy_complete_retires_outstanding_offer", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		slot0 := issueLocal(t, c, 0, 1)
		if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{
			RunnerName: slot0.Runner,
			RunnerID:   c.state.Leases[slot0.Runner].RunnerID,
		}); err != nil {
			t.Fatal(err)
		}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		offer1 := c.device.pollNow(1)
		if offer1 == nil {
			t.Fatal("expected offer on slot 1")
		}
		w.busy = true
		w.assignedJobs = 1
		if err := c.completeDevice(t.Context(), slot0); err != nil {
			t.Fatal(err)
		}
		// Expire the outstanding offer while only 1 job (the still-busy slot0) exists.
		c.state.Leases[offer1.Runner].Local.Expires = time.Now().Add(-time.Second)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 0 {
			t.Fatalf("outstanding offer converted to hosted despite busy cleanup supply: %d", w.dispatched)
		}
		if c.state.Leases[offer1.Runner] != nil {
			t.Fatal("expected surplus offer retired")
		}
	})
}

func TestRemoveRunnerUntypedErrorRetriesWithoutPausingQueue(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	c.device.slots[0].availableUntil = time.Time{}
	singleLease(c.state).Local.Expires = time.Now().Add(-time.Minute)
	w.assignedJobs = 1

	origRunners := c.runners
	c.runners = failingRemoveRunnerAPI{origRunners, errors.New("unexpected status code: 500")}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatalf("untyped RemoveRunner 5xx errored queue: %v", err)
	}
	if c.paused != nil || c.fenceRetryAt[request.Runner].IsZero() || w.dispatched != 0 {
		t.Fatalf("expected retryable backoff without queue pause: paused=%v retryAt=%v dispatched=%d", c.paused, c.fenceRetryAt[request.Runner], w.dispatched)
	}
	// Restore runners API and let retry timer elapse: fencing succeeds and dispatches hosted.
	c.runners = origRunners
	c.fenceRetryAt[request.Runner] = time.Now().Add(-time.Second)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if c.paused != nil || !c.state.Leases[request.Runner].Local.Fenced || w.dispatched != 1 {
		t.Fatalf("expected clean recovery after RemoveRunner 5xx: paused=%v fenced=%v dispatched=%d",
			c.paused, c.state.Leases[request.Runner].Local.Fenced, w.dispatched)
	}
}

type failingRemoveRunnerAPI struct {
	runnerAPI
	err error
}

func (f failingRemoveRunnerAPI) RemoveRunner(context.Context, int64) error {
	return f.err
}

func TestLostFenceResponseCannotReauthorizeRemovedRunner(t *testing.T) {
	c, w, store, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	c.device.slots[0].availableUntil = time.Time{}
	singleLease(c.state).Local.Expires = time.Now().Add(-time.Minute)
	w.assignedJobs = 1

	// RemoveRunner actually deletes on GitHub, then its response times out.
	origRunners := c.runners
	c.runners = failingRemoveRunnerAPI{origRunners, context.DeadlineExceeded}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatalf("lost fence response errored queue: %v", err)
	}
	if !c.state.Leases[request.Runner].Local.FenceIntent {
		t.Fatal("expected FenceIntent persisted before RemoveRunner")
	}
	// Reloading journal preserves FenceIntent.
	if reloaded, err := store.load(c.state.Config); err != nil || !reloaded.Leases[request.Runner].Local.FenceIntent {
		t.Fatalf("FenceIntent did not survive reload: err=%v", err)
	}
	// Delayed JobStarted event must NOT reauthorize the runner while FenceIntent is pending.
	if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{
		RunnerName:    request.Runner,
		RunnerID:      c.state.Leases[request.Runner].RunnerID,
		WorkflowRunID: 77777,
	}); err != nil {
		t.Fatal(err)
	}
	w.busy = false
	auth, err := c.renewDevice(t.Context(), request)
	if err != nil || auth.Continue {
		t.Fatalf("pending-fence runner renewed after delayed JobStarted: %+v err=%v", auth, err)
	}
	// Next reconciliation completes the fence and dispatches the hosted replacement.
	c.runners = origRunners
	c.fenceRetryAt[request.Runner] = time.Now().Add(-time.Second)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if !c.state.Leases[request.Runner].Local.Fenced || c.state.Leases[request.Runner].Local.FenceIntent || w.dispatched != 1 {
		t.Fatalf("expected completed fence + hosted dispatch: fenced=%v intent=%v dispatched=%d",
			c.state.Leases[request.Runner].Local.Fenced, c.state.Leases[request.Runner].Local.FenceIntent, w.dispatched)
	}
}

func TestAsyncCleanupRetryHandlesBusyAndJobStillRunningWithoutPausingOrSpawningHosted(t *testing.T) {
	t.Run("busy_on_async_retry_persists_job_started", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		// Persist CleanupIntent while initial /complete hits a transient error.
		origBootstrap := c.bootstrap
		c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
		_ = c.completeDevice(t.Context(), request)
		if !c.state.Leases[request.Runner].CleanupIntent {
			t.Fatal("expected CleanupIntent persisted")
		}
		// On coordinator retry, GitHub reports runner busy and assignedJobs=1.
		c.bootstrap = origBootstrap
		w.busy = true
		w.assignedJobs = 1
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatalf("async busy cleanup retry errored: %v", err)
		}
		if !c.state.Leases[request.Runner].Local.JobStarted {
			t.Fatal("expected async busy cleanup retry to persist JobStarted")
		}
		if w.dispatched != 0 || c.paused != nil {
			t.Fatalf("unexpected dispatch or pause on async busy cleanup: dispatched=%d paused=%v", w.dispatched, c.paused)
		}
	})

	t.Run("remove_runner_job_still_running_treated_as_busy_retry", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		w.busy = false
		w.assignedJobs = 1
		c.runners = failingRemoveRunnerAPI{c.runners, scaleset.JobStillRunningError}
		if err := c.completeDevice(t.Context(), request); err != nil {
			t.Fatalf("JobStillRunningError on /complete should return 200 OK async retry, got %v", err)
		}
		if !c.state.Leases[request.Runner].Local.JobStarted {
			t.Fatal("expected JobStillRunningError during cleanup to persist JobStarted")
		}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatalf("retry with JobStillRunningError errored: %v", err)
		}
		if c.paused != nil || w.dispatched != 0 {
			t.Fatalf("expected no pause and no phantom dispatch: paused=%v dispatched=%d", c.paused, w.dispatched)
		}
	})
}

func TestBusyCompletionDoesNotTriggerPhantomHostedOverflow(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	id := singleLease(c.state).RunnerID
	if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: request.Runner, RunnerID: id}); err != nil {
		t.Fatal(err)
	}
	w.busy = true
	w.assignedJobs = 1
	// Mac destroys guest and calls /v1/complete while GitHub still reports runner busy.
	if err := c.completeDevice(t.Context(), request); err != nil {
		t.Fatalf("busy completion should return 200 OK after persisting CleanupIntent: %v", err)
	}
	// Redrive with TotalAssignedJobs=1 (the still-dying job on GitHub) must NOT spawn a phantom hosted runner.
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if w.dispatched != 0 {
		t.Fatalf("busy local cleanup triggered phantom hosted overflow: dispatched=%d", w.dispatched)
	}
	// Once GitHub marks the job completed and idle, cleanup finishes cleanly.
	if err := c.HandleJobCompleted(t.Context(), &scaleset.JobCompleted{RunnerName: request.Runner, RunnerID: id, Result: "canceled"}); err != nil {
		t.Fatal(err)
	}
	w.busy = false
	w.assignedJobs = 0
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 0); err != nil {
		t.Fatal(err)
	}
	if len(c.state.Leases) != 0 {
		t.Fatalf("expected completed cleanup lease removed, remaining=%d", len(c.state.Leases))
	}
}

func TestFailedHostedBootstrapBacksOffHostedOnlyWithoutBlockingLocalOffers(t *testing.T) {
	c, w, _ := concurrentFixture(t, 1)
	c.device.slots[0].availableUntil = time.Time{}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if w.dispatched != 1 {
		t.Fatalf("expected initial hosted dispatch, got %d", w.dispatched)
	}
	w.run.Status, w.run.Conclusion = "completed", "failure"
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatalf("hosted failure errored queue: %v", err)
	}
	if c.paused != nil || !c.hostedBackoffActive() {
		t.Fatalf("expected hosted-only backoff without queue pause: paused=%v backoff=%v", c.paused, c.hostedBackoffActive())
	}
	c.device.pollNow(0)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatalf("local admission blocked during hosted backoff: %v", err)
	}
	offer := c.device.pollNow(0)
	if offer == nil {
		t.Fatal("expected local offer during hosted backoff")
	}
}

func TestUnansweredOfferExpiryClearsAllIdleSlotAvailability(t *testing.T) {
	c, _, _ := concurrentFixture(t, 3)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	offer := c.device.pollNow(0)
	if offer == nil {
		t.Fatal("expected offer on slot 0")
	}
	c.state.Leases[offer.Runner].Local.Expires = time.Now().Add(-time.Second)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	for slot := 1; slot < 3; slot++ {
		if c.device.slotIdle(slot) {
			t.Fatalf("slot %d remained advertised after unanswered offer expiry", slot)
		}
	}
}

func TestPollDisconnectClearsSlotAvailability(t *testing.T) {
	c, _, _ := concurrentFixture(t, 0)
	loop := newCoordinatorLoop(t.Context(), c)
	router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() {
		_, pollErr := router.poll(ctx, deviceRequest{DeviceID: testDevice, Slot: 0})
		done <- pollErr
	}()
	advertised := false
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		if router.queue.slotIdle(0) {
			advertised = true
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if !advertised {
		cancel()
		<-done
		t.Fatal("poll never advertised slot availability")
	}
	cancel()
	if err := <-done; err == nil {
		t.Fatal("expected canceled poll error")
	}
	if router.queue.slotIdle(0) {
		t.Fatal("disconnected poll retained slot availability")
	}
}

func TestRenewIncludesTrustedWorkflowRunIDAndSkipsRedundantBusyReads(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	busyCalls := 0
	c.bootstrap = busyCounter{w, &busyCalls}
	id := singleLease(c.state).RunnerID
	if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{
		RunnerName:    request.Runner,
		RunnerID:      id,
		WorkflowRunID: 987654321,
	}); err != nil {
		t.Fatal(err)
	}
	auth, err := c.renewDevice(t.Context(), request)
	if err != nil || !auth.Continue || auth.WorkflowRunID != 987654321 {
		t.Fatalf("unexpected renew response: %+v err=%v", auth, err)
	}
	if busyCalls != 0 {
		t.Fatalf("expected 0 runnerBusy REST calls right after JobStarted event, got %d", busyCalls)
	}
}

type busyCounter struct {
	bootstrapAPI
	calls *int
}

func (b busyCounter) runnerBusy(ctx context.Context, repo string, id int) (bool, error) {
	*b.calls++
	return b.bootstrapAPI.runnerBusy(ctx, repo, id)
}

type failingBusyAPI struct {
	bootstrapAPI
	err error
}

func (f failingBusyAPI) runnerBusy(context.Context, string, int) (bool, error) {
	return false, f.err
}

func (q *deviceQueue) slotIdle(index int) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.slots[index].idle(time.Now())
}

func TestAsyncLocalCleanupSDK500RetriesWithoutPausingAndInconclusiveBusyRetainsSupply(t *testing.T) {
	t.Run("sdk_500_on_async_remove_recovers_cleanly", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		w.busy = true
		w.assignedJobs = 1
		if err := c.completeDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		// Runner becomes idle, but async RemoveRunner returns untyped SDK 500.
		w.busy = false
		origRunners := c.runners
		c.runners = failingRemoveRunnerAPI{origRunners, errors.New("unexpected status code: 500")}
		c.cleanupRetry[request.Runner] = leaseRetry{until: time.Now().Add(-time.Second)}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatalf("async SDK 500 errored queue: %v", err)
		}
		if c.paused != nil {
			t.Fatalf("async SDK 500 paused queue permanently: %v", c.paused)
		}
		// Recovery succeeds and serves the next job.
		c.runners = origRunners
		c.cleanupRetry[request.Runner] = leaseRetry{until: time.Now().Add(-time.Second)}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 0); err != nil {
			t.Fatal(err)
		}
		if len(c.state.Leases) != 0 || c.paused != nil {
			t.Fatalf("expected empty journal and unpaused queue: leases=%d paused=%v", len(c.state.Leases), c.paused)
		}
	})

	t.Run("inconclusive_503_busy_check_keeps_supply_until_confirmed", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		c.device.slots[0].availableUntil = time.Time{}
		w.busy = true
		w.assignedJobs = 1
		c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
		_ = c.completeDevice(t.Context(), request)
		// Even before JobStarted arrives, unresolved CleanupIntent counts as supply so no hosted runner spawns.
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 0 {
			t.Fatalf("inconclusive busy cleanup dispatched phantom hosted runner: %d", w.dispatched)
		}
	})
}

func TestFenceTimeoutPreservesRetryAndFenceIntentIgnoresBackwardClockStep(t *testing.T) {
	t.Run("deadline_exceeded_during_offer_fence_does_not_pause_queue", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		slot0 := issueLocal(t, c, 0, 1)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		offer1 := c.device.pollNow(1)
		if offer1 == nil {
			t.Fatal("expected offer on slot 1")
		}
		c.state.Leases[slot0.Runner].Local.Expires = time.Now().Add(-time.Minute)
		c.state.Leases[offer1.Runner].Local.Expires = time.Now().Add(-time.Second)
		w.assignedJobs = 1

		deadlineCtx, cancel := context.WithDeadline(t.Context(), time.Now().Add(20*time.Millisecond))
		defer cancel()
		origRunners := c.runners
		c.runners = blockingRemoveRunnerAPI{origRunners}
		if _, err := c.HandleDesiredRunnerCount(deadlineCtx, 1); err != nil {
			t.Fatalf("fence timeout errored queue: %v", err)
		}
		if c.paused != nil || c.fenceRetryAt[slot0.Runner].IsZero() {
			t.Fatalf("expected retryable backoff without queue pause: paused=%v retryAt=%v", c.paused, c.fenceRetryAt[slot0.Runner])
		}
		// Recover API and verify next retry completes fence and dispatches hosted.
		c.runners = origRunners
		c.fenceRetryAt[slot0.Runner] = time.Now().Add(-time.Second)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if c.paused != nil || w.dispatched != 1 {
			t.Fatalf("expected recovery after deadline timeout: paused=%v dispatched=%d", c.paused, w.dispatched)
		}
	})

	t.Run("fence_intent_with_backward_clock_step_still_fences", func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		c.device.slots[0].availableUntil = time.Time{}
		lease := c.state.Leases[request.Runner]
		lease.Local.FenceIntent = true
		lease.Local.Expires = time.Now().Add(5 * time.Minute) // simulated backward clock step
		w.assignedJobs = 1
		if lease.countsAsSupply() {
			t.Fatal("FenceIntent lease must not count as supply")
		}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if !c.state.Leases[request.Runner].Local.Fenced || w.dispatched != 1 {
			t.Fatalf("expected FenceIntent completed despite future Expires: fenced=%v dispatched=%d", c.state.Leases[request.Runner].Local.Fenced, w.dispatched)
		}
	})
}

func TestAsyncCleanupWakesWaitingLongPollAndRechecksLiveSibling(t *testing.T) {
	c, _, _ := concurrentFixture(t, 0)
	loop := newCoordinatorLoop(t.Context(), c)
	router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
	if err != nil {
		t.Fatal(err)
	}
	// Issue slot 0, then start a live poll on slot 0 while CleanupIntent holds the slot.
	c.device.pollNow(0)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	offer := c.device.pollNow(0)
	if offer == nil {
		t.Fatal("expected offer")
	}
	req := deviceRequest{DeviceID: testDevice, Owner: c.state.Owner, Runner: offer.Runner, Slot: 0}
	if _, err := c.acceptDevice(t.Context(), req); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan *deviceOffer, 1)
	go func() {
		o, _ := router.poll(ctx, deviceRequest{DeviceID: testDevice, Slot: 0})
		done <- o
	}()
	// Wait until poll registers as active.
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		router.queue.mu.Lock()
		active := router.queue.slots[0].polling
		router.queue.mu.Unlock()
		if active {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	// Complete cleanup: slot becomes immediately claimable without waiting 20s for poll timeout.
	if err := c.completeDevice(t.Context(), req); err != nil {
		t.Fatal(err)
	}
	if !router.queue.slotIdle(0) {
		t.Fatal("expected live waiting poll to make slot immediately claimable after async cleanup")
	}
	cancel()
	<-done
}

type blockingRemoveRunnerAPI struct {
	runnerAPI
}

func (b blockingRemoveRunnerAPI) RemoveRunner(ctx context.Context, _ int64) error {
	<-ctx.Done()
	return ctx.Err()
}

type recordingRemoveErrorAPI struct {
	runnerAPI
	mu       sync.Mutex
	err      error
	attempts []time.Time
}

func (r *recordingRemoveErrorAPI) RemoveRunner(ctx context.Context, id int64) error {
	r.mu.Lock()
	r.attempts = append(r.attempts, time.Now())
	err := r.err
	r.mu.Unlock()
	if err != nil {
		return err
	}
	return r.runnerAPI.RemoveRunner(ctx, id)
}

func TestLocalCleanupRetrySpacingInEventLoopAndStartupProtection(t *testing.T) {
	t.Run("sdk_500_after_busy_complete_spaces_retries_by_cleanup_delay", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, request := localFixture(t)
			if _, err := c.acceptDevice(t.Context(), request); err != nil {
				t.Fatal(err)
			}
			w.busy = true
			if err := c.completeDevice(t.Context(), request); err != nil {
				t.Fatalf("busy /v1/complete must return 200 OK: %v", err)
			}
			// Now runner becomes idle, but RemoveRunner returns an untyped SDK 500 across multiple intervals.
			w.busy = false
			rec := &recordingRemoveErrorAPI{runnerAPI: c.runners, err: errors.New("sdk 500 internal error")}
			c.runners = rec

			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
				cancel()
				t.Fatal(err)
			}
			startLoops(t, cancel, []*coordinatorLoop{loop})
			if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			// Advance across 3 retry intervals (first is the initial 5s busy backoff, then two 5s SDK retry windows).
			for range 3 {
				time.Sleep(cleanupRetryDelay)
				synctest.Wait()
			}
			rec.mu.Lock()
			attempts := append([]time.Time(nil), rec.attempts...)
			rec.mu.Unlock()
			if len(attempts) != 3 {
				t.Fatalf("expected exactly 3 spaced RemoveRunner attempts across 3 intervals, got %d (%v)", len(attempts), attempts)
			}
			for i := 1; i < len(attempts); i++ {
				if gap := attempts[i].Sub(attempts[i-1]); gap < cleanupRetryDelay {
					t.Fatalf("tight retry loop detected between attempt %d and %d: gap=%v < %v", i-1, i, gap, cleanupRetryDelay)
				}
			}
		})
	})

	t.Run("protect_cold_devices_advances_busy_cleanup_backoff", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, request := localFixture(t)
			if _, err := c.acceptDevice(t.Context(), request); err != nil {
				t.Fatal(err)
			}
			w.busy = true
			if err := c.completeDevice(t.Context(), request); err != nil {
				t.Fatal(err)
			}
			c.demandUnavailable = true
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			loop.demandObserved = false
			if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
				cancel()
				t.Fatal(err)
			}
			startLoops(t, cancel, []*coordinatorLoop{loop})
			// Expire initial 5s backoff while runner stays busy: protectColdDevices must advance to 10s, not spin.
			time.Sleep(cleanupRetryDelay)
			synctest.Wait()
			if err := loop.invoke(t.Context(), func(context.Context) error {
				retryAt := c.cleanupRetry[request.Runner].until
				if !retryAt.After(time.Now().Add(cleanupRetryDelay)) {
					t.Fatalf("expected startup redrive to advance busy backoff beyond %v, got %v", cleanupRetryDelay, time.Until(retryAt))
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
		})
	})
}

func TestInconclusiveBusyCleanupBlocksSiblingExpiredOfferConversionInBothOrders(t *testing.T) {
	for _, cleanupFirst := range []bool{true, false} {
		name := "offer_before_cleanup"
		if cleanupFirst {
			name = "cleanup_before_offer"
		}
		t.Run(name, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issued := issueLocal(t, c, 0, 2)
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
				t.Fatal(err)
			}
			offer := c.device.pollNow(1)
			if offer == nil {
				t.Fatal("expected offer on slot 1")
			}
			// Re-key leases to deterministically test both alphabetical UUID orderings.
			issuedLease := c.state.Leases[issued.Runner]
			offerLease := c.state.Leases[offer.Runner]
			delete(c.state.Leases, issued.Runner)
			delete(c.state.Leases, offer.Runner)
			if cleanupFirst {
				issuedLease.Name = "yieldd-bootstrap-00000000-0000-4000-8000-000000000001"
				offerLease.Name = "yieldd-bootstrap-ffffffff-ffff-4000-8000-ffffffffffff"
			} else {
				offerLease.Name = "yieldd-bootstrap-00000000-0000-4000-8000-000000000001"
				issuedLease.Name = "yieldd-bootstrap-ffffffff-ffff-4000-8000-ffffffffffff"
			}
			c.state.Leases[issuedLease.Name] = issuedLease
			c.state.Leases[offerLease.Name] = offerLease
			issuedLease.CleanupIntent = true
			issuedLease.Local.JobStarted = false
			offerLease.Local.Expires = time.Now().Add(-time.Second)

			w.busy = true
			w.assignedJobs = 1
			c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			if w.dispatched != 0 {
				t.Fatalf("inconclusive busy cleanup allowed sibling offer conversion in order %s: dispatched=%d", name, w.dispatched)
			}
		})
	}

	t.Run("event_loop_spaces_inconclusive_cleanup_with_expired_sibling_offer", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issued := issueLocal(t, c, 0, 2)
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
				t.Fatal(err)
			}
			offer := c.device.pollNow(1)
			if offer == nil {
				t.Fatal("expected offer on slot 1")
			}
			c.state.Leases[issued.Runner].CleanupIntent = true
			c.state.Leases[issued.Runner].Local.JobStarted = false
			c.state.Leases[offer.Runner].Local.Expires = time.Now().Add(-time.Second)

			w.busy = true
			w.assignedJobs = 1
			rec := &recordingBusyErrorAPI{bootstrapAPI: w, err: &apiError{status: 503}}
			c.bootstrap = rec

			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
				cancel()
				t.Fatal(err)
			}
			startLoops(t, cancel, []*coordinatorLoop{loop})
			if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			for range 2 {
				time.Sleep(cleanupRetryDelay)
				synctest.Wait()
			}
			rec.mu.Lock()
			attempts := append([]time.Time(nil), rec.attempts...)
			rec.mu.Unlock()
			if len(attempts) != 3 {
				t.Fatalf("expected exactly 3 spaced busy-check attempts (initial + 2 intervals), got %d (%v)", len(attempts), attempts)
			}
			for i := 1; i < len(attempts); i++ {
				if gap := attempts[i].Sub(attempts[i-1]); gap < cleanupRetryDelay {
					t.Fatalf("expired sibling offer caused tight retry loop: gap=%v < %v", gap, cleanupRetryDelay)
				}
			}
			if w.dispatched != 0 {
				t.Fatalf("expected zero hosted dispatches while cleanup stayed inconclusive, got %d", w.dispatched)
			}
		})
	})

	t.Run("fresh_sibling_offer_still_accepted_during_inconclusive_cleanup", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		issued := issueLocal(t, c, 0, 2)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		offer := c.device.pollNow(1)
		if offer == nil {
			t.Fatal("expected fresh offer on slot 1")
		}
		c.state.Leases[issued.Runner].CleanupIntent = true
		c.state.Leases[issued.Runner].Local.JobStarted = false

		w.busy = true
		w.assignedJobs = 2
		c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		// Fresh sibling offer must still be accepted cleanly without HTTP 410.
		if !c.demandRetryAt.IsZero() {
			t.Fatalf("inconclusive cleanup should not set demandRetryAt: %v", c.demandRetryAt)
		}
		if _, err := c.acceptDevice(t.Context(), requestFor(offer)); err != nil {
			t.Fatalf("expected fresh sibling offer to be accepted during inconclusive cleanup: %v", err)
		}
	})
}

type recordingBusyErrorAPI struct {
	bootstrapAPI
	mu       sync.Mutex
	err      error
	attempts []time.Time
}

func (r *recordingBusyErrorAPI) runnerBusy(ctx context.Context, name string, runnerID int) (bool, error) {
	r.mu.Lock()
	r.attempts = append(r.attempts, time.Now())
	err := r.err
	r.mu.Unlock()
	if err != nil {
		return false, err
	}
	return r.bootstrapAPI.runnerBusy(ctx, name, runnerID)
}

func TestLocalCleanupDeadlineRetriesWithoutPausing(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		w.busy = true
		if err := c.completeDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		time.Sleep(cleanupRetryDelay)
		w.busy = false
		runners := c.runners
		c.runners = blockingRemoveRunnerAPI{runners}
		ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
		defer cancel()
		if _, err := c.HandleDesiredRunnerCount(ctx, 0); err != nil {
			t.Fatal(err)
		}
		if c.paused != nil || !c.state.Leases[request.Runner].CleanupIntent || !c.cleanupRetry[request.Runner].until.After(time.Now()) {
			t.Fatalf("cleanup failed to retain a retry on a live queue: %v", c.paused)
		}
		c.runners = runners
		time.Sleep(time.Until(c.cleanupRetry[request.Runner].until))
		if n, err := c.HandleDesiredRunnerCount(t.Context(), 0); n != 0 || err != nil {
			t.Fatal(n, err)
		}
	})
}

func TestUncertainCleanupReservesOnlyItsOwnJob(t *testing.T) {
	c, w, store := concurrentFixture(t, 3)
	first := issueLocal(t, c, 0, 2)
	second := issueLocal(t, c, 1, 2)
	c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
	for _, request := range []deviceRequest{first, second} {
		if err := c.completeDevice(t.Context(), request); err == nil {
			t.Fatal("expected the busy lookup to fail")
		}
	}
	saved, err := store.load(c.state.Config)
	if err != nil {
		t.Fatal(err)
	}
	c.state = saved
	w.assignedJobs = 3
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 3); err != nil {
		t.Fatal(err)
	}
	offer := c.device.pollNow(2)
	if offer == nil {
		t.Fatal("independent third job did not get a local offer")
	}
	w.assignedJobs = 2
	if _, err := c.acceptDevice(t.Context(), requestFor(offer)); err == nil {
		t.Fatal("accepted an offer without excess demand")
	}
}

func TestHybridRetiredOfferWakesForSiblingDuringHostedBackoff(t *testing.T) {
	for _, phase := range []string{"expired", "declined"} {
		t.Run(phase, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			wake := make(chan struct{}, 1)
			c.device.wake = map[string]chan struct{}{c.state.Owner: wake}
			w.assignedJobs = 1
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			offer := c.device.pollNow(0)
			c.device.clearAvailability(1)
			if phase == "declined" {
				if err := c.declineDevice(requestFor(offer)); err != nil {
					t.Fatal(err)
				}
			} else {
				c.state.Leases[offer.Runner].Local.Expires = time.Now().Add(-time.Second)
			}
			c.hostedBackoffUntil = time.Now().Add(time.Minute)
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			select {
			case <-wake:
			default:
			} // Drain any redrive caused by retiring the offer.
			c.device.pollNow(1)
			select {
			case <-wake:
			default:
				t.Fatal("fresh sibling capacity did not wake its waiting queue")
			}
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			if c.device.pollNow(1) == nil {
				t.Fatal("no replacement local offer")
			}
		})
	}
}

func TestAcceptReservesExpiredIssuedSiblingAndUncertainCleanup(t *testing.T) {
	c, w, _ := concurrentFixture(t, 3)
	first := issueLocal(t, c, 0, 3)
	second := issueLocal(t, c, 1, 3)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 3); err != nil {
		t.Fatal(err)
	}
	offer := c.device.pollNow(2)
	if offer == nil {
		t.Fatal("missing third offer")
	}
	c.state.Leases[first.Runner].CleanupIntent = true
	c.state.Leases[second.Runner].Local.Expires = time.Now().Add(-time.Second)
	w.assignedJobs = 2
	_, err := c.acceptDevice(t.Context(), requestFor(offer))
	var rejected *deviceError
	if !errors.As(err, &rejected) || rejected.status != 410 || len(w.runners) != 2 {
		t.Fatal(err, w.runners)
	}
	w.assignedJobs = 3
	if _, err := c.acceptDevice(t.Context(), requestFor(offer)); err != nil {
		t.Fatal(err)
	}
}

func TestFenceStopsOnceDemandIsCovered(t *testing.T) {
	c, w, _ := concurrentFixture(t, 2)
	first := issueLocal(t, c, 0, 2)
	second := issueLocal(t, c, 1, 2)
	for _, req := range []deviceRequest{first, second} {
		c.state.Leases[req.Runner].Local.Expires = time.Now().Add(-time.Second)
	}
	w.busy = true
	w.assignedJobs = 1
	calls := 0
	c.bootstrap = busyCounter{w, &calls}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if calls != 1 || len(w.runners) != 2 || w.dispatched != 0 {
		t.Fatal(calls, len(w.runners), w.dispatched)
	}
}

func TestIndependentJobCanUseLocalSlotWhileSiblingNeedsFence(t *testing.T) {
	c, w, _ := concurrentFixture(t, 2)
	first := issueLocal(t, c, 0, 1)
	c.state.Leases[first.Runner].Local.Expires = time.Now().Add(-time.Second)
	c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
	w.assignedJobs = 1
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if !c.fenceRetryAt[first.Runner].After(time.Now()) {
		t.Fatal("expected pending fence retry")
	}
	w.assignedJobs = 2
	issueLocal(t, c, 1, 2)
}

func TestFinalCleanupSaveConsumesCallbackBudget(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, store := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 2)
		second := issueLocal(t, c, 1, 2)
		c.state.Leases[first.Runner].CleanupIntent = true
		w.assignedJobs = 1
		ctx, cancel := context.WithTimeout(t.Context(), time.Second)
		defer cancel()
		c.save = func(s *state) error {
			if s.Leases[first.Runner] == nil {
				<-ctx.Done()
			}
			return store.save(s)
		}
		if _, err := c.HandleDesiredRunnerCount(ctx, 1); err != nil {
			t.Fatal(err)
		}
		if c.paused != nil || c.state.Leases[first.Runner] != nil || c.state.Leases[second.Runner] == nil || !c.demandRetryAt.After(time.Now()) {
			t.Fatal("expected a fresh reconciliation turn after cleanup", c.paused, c.demandRetryAt)
		}
	})
}

func TestExpiredPollCannotRepublishAvailability(t *testing.T) {
	c, _, _ := concurrentFixture(t, 1)
	q := c.device
	q.setPolling(0, true)
	q.expireAllAvailability()
	q.pollNow(0)
	if q.canClaim(c.state.Owner) {
		t.Fatal("invalidated poll republished availability")
	}
	q.setPolling(0, false)
	q.pollNow(0)
	if !q.canClaim(c.state.Owner) {
		t.Fatal("fresh poll did not restore availability")
	}
}

func TestHostedRetrySurvivesCoordinatorCallCrossingDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		startLoops(t, cancel, []*coordinatorLoop{loop})
		if err := loop.invoke(t.Context(), func(context.Context) error {
			loop.demandObserved = true
			loop.desiredCount, w.assignedJobs = 1, 1
			c.hostedBackoffUntil = time.Now().Add(cleanupRetryDelay)
			time.Sleep(2 * cleanupRetryDelay)
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if w.dispatched != 1 {
			t.Fatalf("expected dispatch after backoff, got %d", w.dispatched)
		}
	})
}

func TestFullHybridQueuesKeepTheirTurnForReturningSlot(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		router, loops, worlds := routerFixture(t, false)
		for i, loop := range loops {
			worlds[i].assignedJobs = 2
			if _, err := loop.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
				t.Fatal(err)
			}
			synctest.Wait()
			if worlds[i].dispatched != 1 {
				t.Fatalf("queue %d did not fill its hosted slot", i)
			}
		}
		if _, err := loops[0].HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		router.queue.pollNow(0)
		synctest.Wait()
		offer := router.queue.pollNow(0)
		if offer == nil || offer.Owner != loops[0].worker.state.Owner {
			t.Fatal("first queue lost its FIFO turn", offer)
		}
	})
}

func TestFenceBackoffYieldsIdleSlotToAnotherQueue(t *testing.T) {
	c, w, _ := concurrentFixture(t, 2)
	first := issueLocal(t, c, 0, 1)
	c.state.Leases[first.Runner].Local.Expires = time.Now().Add(-time.Second)
	w.assignedJobs = 1
	c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
	c.device.wait(c.state.Owner)
	c.device.wait("other")
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if slot, ok := c.device.claim("other", "sibling"); !ok || slot != 1 {
		t.Fatal("queue waiting on GitHub blocked an independent queue", slot, ok)
	}
}

func TestIndependentOfferCanExpireBeforeSiblingFenceRetry(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 1)
		c.state.Leases[first.Runner].Local.Expires = time.Now().Add(-time.Second)
		w.assignedJobs = 1
		c.bootstrap = failingBusyAPI{w, &apiError{status: 503}}
		c.fenceDelay = map[string]time.Duration{first.Runner: 30 * time.Second}
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		startLoops(t, cancel, []*coordinatorLoop{loop})
		if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if err := loop.invoke(t.Context(), func(context.Context) error { w.assignedJobs = 2; return nil }); err != nil {
			t.Fatal(err)
		}
		router.queue.pollNow(1)
		if _, err := loop.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		if offer := router.queue.pollNow(1); offer == nil {
			t.Fatal("missing independent offer")
		}
		time.Sleep(offerLifetime)
		synctest.Wait()
		if w.dispatched != 1 || !c.fenceRetryAt[first.Runner].After(time.Now()) {
			t.Fatal("missed independent offer expiry during fence backoff", w.dispatched, c.fenceRetryAt)
		}
	})
}

type unavailableRunnerLookup struct {
	bootstrapAPI
	runnerID int
}

func (api unavailableRunnerLookup) runnerBusy(ctx context.Context, repository string, id int) (bool, error) {
	if id == api.runnerID {
		return false, &apiError{status: 503}
	}
	return api.bootstrapAPI.runnerBusy(ctx, repository, id)
}

func TestFenceFailureLeavesIndependentSiblingRemovable(t *testing.T) {
	c, w, _ := concurrentFixture(t, 2)
	issueLocal(t, c, 0, 2)
	issueLocal(t, c, 1, 2)
	names := c.names()
	for _, name := range names {
		c.state.Leases[name].Local.Expires = time.Now().Add(-time.Second)
	}
	c.bootstrap = unavailableRunnerLookup{w, c.state.Leases[names[0]].RunnerID}
	w.assignedJobs = 2
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
		t.Fatal(err)
	}
	if c.state.Leases[names[1]].Local.Fenced {
		t.Fatal("second fence ran on the same turn")
	}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
		t.Fatal(err)
	}
	if !c.fenceRetryAt[names[0]].After(time.Now()) || !c.state.Leases[names[1]].Local.Fenced || w.dispatched != 1 {
		t.Fatal("expected one deferred fence and one replacement", c.fenceRetryAt, w.dispatched)
	}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
		t.Fatal(err)
	}
	if w.dispatched != 1 {
		t.Fatal("duplicate replacement while the first fence is uncertain")
	}
}

func TestDueFenceRefreshesDemandEvenWhenSiblingCoversListenerCount(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 2)
		second := issueLocal(t, c, 1, 2)
		c.state.Leases[first.Runner].Local.Expires = time.Now().Add(-time.Second)
		c.state.Leases[second.Runner].Local.JobStarted = true
		c.scheduleFenceRetry(first.Runner)
		c.refreshDemand = false
		w.assignedJobs = 2
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		loop.desiredCount, loop.demandObserved = 1, true
		startLoops(t, cancel, []*coordinatorLoop{loop})
		time.Sleep(cleanupRetryDelay)
		synctest.Wait()
		if w.dispatched != 1 || !c.state.Leases[first.Runner].Local.Fenced {
			t.Fatal("stale listener count covered by sibling suppressed the fence retry", w.dispatched)
		}
	})
}

func TestCompletionWakesOfferBlockedOnFence(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 2)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		offer := c.device.pollNow(1)
		if offer == nil {
			t.Fatal("missing sibling offer")
		}
		c.state.Leases[first.Runner].Local.Expires = time.Now().Add(-time.Second)
		c.state.Leases[offer.Runner].Local.Expires = time.Now().Add(-time.Second)
		w.assignedJobs = 1
		c.bootstrap = unavailableRunnerLookup{w, c.state.Leases[first.Runner].RunnerID}
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			cancel()
			t.Fatal(err)
		}
		startLoops(t, cancel, []*coordinatorLoop{loop})
		if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if c.fenceBlockedOffer != offer.Runner {
			t.Fatal("offer did not wait for fence")
		}
		if err := loop.invoke(t.Context(), func(ctx context.Context) error {
			return c.HandleJobCompleted(ctx, &scaleset.JobCompleted{RunnerName: first.Runner, RunnerID: c.state.Leases[first.Runner].RunnerID})
		}); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if !c.fenceRetryAt[first.Runner].IsZero() || w.dispatched != 1 {
			t.Fatal("completion failed to unblock conversion", c.fenceRetryAt, w.dispatched)
		}
	})
}

func TestTerminalHostedFailureKeepsHybridQueueAvailable(t *testing.T) {
	c, w, _ := concurrentFixture(t, 0)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	w.run.Status, w.run.Conclusion = "completed", "startup_failure"
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if !c.hostedDisabled || len(c.state.Leases) != 0 {
		t.Fatal("expected cleaned and disabled hosted fallback")
	}
	c.device.pollNow(0)
	issueLocal(t, c, 0, 1)
	if w.dispatched != 1 {
		t.Fatal("retried disabled hosted provisioning")
	}
}
