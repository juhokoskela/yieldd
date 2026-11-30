package main

import (
	"context"
	"fmt"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestHybridCleanupRetryStillAllowsLocal(t *testing.T) {
	for _, conclusion := range []string{"startup_failure", "rejected"} {
		t.Run(conclusion, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 1)
				issueLocal(t, c, 0, 1)
				w.assignedJobs = 2
				if conclusion == "rejected" {
					w.dispatchErr, w.lookupErr = &apiError{422}, fmt.Errorf("scale set lookup unavailable")
				}
				if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
					t.Fatal(err)
				}
				if conclusion == "startup_failure" {
					w.run.Status, w.run.Conclusion = "completed", conclusion
					w.deleteErr = &apiError{502}
					if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
						t.Fatal(err)
					}
				}
				w.deleteErr, w.lookupErr = nil, nil
				time.Sleep(cleanupRetryDelay)
				if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
					t.Fatal(err)
				}
				if !c.hostedDisabled || len(c.state.Leases) != 1 {
					t.Fatal("expected hosted cleanup to have succeeded")
				}
				c.device.pollNow(1)
				if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
					t.Fatal(err)
				}
				if c.device.pollNow(1) == nil {
					t.Fatalf("successful cleanup left local unavailable: pause=%v, hostedDisabled=%v", c.paused, c.hostedDisabled)
				}
			})
		})
	}
}

func TestRateLimitedCleanupHonorsProviderDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
		until := time.Now().Add(3 * time.Minute)
		w.dispatchErr = &rateLimitError{&apiError{403}, until}
		w.deleteErr = &rateLimitError{&apiError{403}, until}
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		name := c.names()[0]
		w.deleteErr = nil
		time.Sleep(cleanupRetryDelay)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if c.state.Leases[name] == nil {
			t.Fatal("cleanup retried before provider deadline")
		}
		time.Sleep(time.Until(until))
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if c.state.Leases[name] != nil {
			t.Fatal("cleanup did not resume at provider deadline")
		}
	})
}

func TestRetiredOfferRequiresFreshPlacementDemand(t *testing.T) {
	for _, test := range []struct {
		name         string
		firstReadErr error
	}{
		{"immediate", nil},
		{"after timeout", context.DeadlineExceeded},
	} {
		t.Run(test.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 1)
				c.device.pollNow(0)
				desired := func() {
					t.Helper()
					if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
						t.Fatal(err)
					}
				}
				desired()
				if c.device.pollNow(0) == nil {
					t.Fatal("expected local offer")
				}
				time.Sleep(offerLifetime)
				w.assignedJobs = 0
				if test.firstReadErr != nil {
					w.demandErr = test.firstReadErr
					desired()
					if c.demandRetryAt.IsZero() {
						t.Fatal("expected demand retry")
					}
					time.Sleep(time.Until(c.demandRetryAt))
					w.demandErr = nil
				}
				for range 3 {
					reads := w.demandCalls
					desired()
					if len(c.state.Leases) != 0 || w.dispatched != 0 || w.demandCalls == reads {
						t.Fatal("stale listener demand survived offer retirement", w.dispatched, w.demandCalls)
					}
				}
			})
		})
	}
}

func TestPersistentFailuresKeepMaximumBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
		for attempt := range 9 {
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			if w.dispatched != attempt+1 {
				t.Fatalf("dispatch %d did not happen", attempt+1)
			}
			w.run.Status, w.run.Conclusion = "completed", "failure"
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
				t.Fatal(err)
			}
			want := min(cleanupRetryDelay<<attempt, hostedMaximumBackoffDelay)
			if c.hostedBackoffDelay != want {
				t.Fatalf("attempt %d: got backoff %v, want %v", attempt+1, c.hostedBackoffDelay, want)
			}
			time.Sleep(time.Until(c.hostedBackoffUntil))
		}
		time.Sleep(hostedMaximumBackoffDelay)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		w.run.Status, w.run.Conclusion = "completed", "failure"
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		if c.hostedBackoffDelay != cleanupRetryDelay {
			t.Fatal("quiet interval did not reset backoff", c.hostedBackoffDelay)
		}
	})
}

func TestOverlappingHostedAttemptsKeepCappedBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := multipleFallbackFixture(t, 2)
		c.lastHostedFailure = time.Now()
		c.hostedBackoffDelay = hostedMaximumBackoffDelay
		c.hostedBackoffUntil = time.Now().Add(hostedMaximumBackoffDelay)
		time.Sleep(hostedMaximumBackoffDelay)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		first := w.run
		time.Sleep(hostedMaximumBackoffDelay)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 2 {
			t.Fatalf("expected two overlapping attempts, got %d", w.dispatched)
		}
		first.Status, first.Conclusion = "completed", "failure"
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		if c.hostedBackoffDelay != hostedMaximumBackoffDelay {
			t.Fatalf("active attempts reset cooldown to %v", c.hostedBackoffDelay)
		}
	})
}

type fenceGate struct {
	bootstrapAPI
	first, second int
	firstEntered  chan struct{}
	releaseFirst  chan struct{}
}

func (b fenceGate) runnerBusy(ctx context.Context, repository string, id int) (bool, error) {
	switch id {
	case b.first:
		close(b.firstEntered)
		<-b.releaseFirst
	case b.second:
		time.Sleep(29 * time.Second)
	}
	return b.bootstrapAPI.runnerBusy(ctx, repository, id)
}

func TestQueuedRenewalGetsTurnBetweenFences(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 4)
		issued := make(map[string]deviceRequest)
		for slot := range 4 {
			request := issueLocal(t, c, slot, 4)
			issued[request.Runner] = request
		}
		names := c.names()
		for _, name := range names[:2] {
			c.state.Leases[name].Local.Expires = time.Now().Add(-time.Second)
		}
		w.assignedJobs = 3
		gate := fenceGate{w, c.state.Leases[names[0]].RunnerID, c.state.Leases[names[1]].RunnerID, make(chan struct{}), make(chan struct{})}
		c.bootstrap = gate
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			cancel()
			t.Fatal(err)
		}
		startLoops(t, cancel, []*coordinatorLoop{loop})
		scaled := make(chan error, 1)
		go func() {
			_, err := loop.HandleDesiredRunnerCount(t.Context(), 3)
			scaled <- err
		}()
		<-gate.firstEntered
		event := make(chan error, 1)
		go func() {
			_, err := loop.HandleDesiredRunnerCount(t.Context(), 3)
			event <- err
		}()
		synctest.Wait()
		renewed := make(chan error, 2)
		for _, name := range names[2:] {
			go func() {
				ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
				defer cancel()
				renewed <- loop.invokeRenewal(ctx, func(ctx context.Context) error {
					auth, err := c.renewDevice(ctx, issued[name])
					if err == nil && !auth.Continue {
						return fmt.Errorf("renewal denied")
					}
					return err
				})
			}()
		}
		synctest.Wait()
		close(gate.releaseFirst)
		if err := <-scaled; err != nil {
			t.Fatal(err)
		}
		if err := <-event; err != nil {
			t.Fatal(err)
		}
		for range 2 {
			if err := <-renewed; err != nil {
				t.Fatalf("queued renewal waited behind second fence: %v", err)
			}
		}
	})
}

func TestDesiredCountGetsFullBudgetAfterSlowRenewals(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const slots = 4
		c, w, _ := concurrentFixture(t, slots)
		requests := make([]deviceRequest, slots)
		for slot := range slots {
			requests[slot] = issueLocal(t, c, slot, slots)
		}
		loop := newCoordinatorLoop(t.Context(), c)
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
		if err != nil {
			t.Fatal(err)
		}
		w.assignedJobs = slots + 1
		scaled := make(chan error, 1)
		go func() {
			_, err := loop.HandleDesiredRunnerCount(t.Context(), slots+1)
			scaled <- err
		}()
		// Choose the listener callback while all four renewals are waiting.
		call := <-loop.calls
		renewed := make(chan error, slots)
		for _, request := range requests {
			go func() {
				renewed <- router.invokeRenewal(t.Context(), request, func(ctx context.Context, worker *coordinator) error {
					time.Sleep(15*time.Second + 250*time.Millisecond)
					auth, err := worker.renewDevice(ctx, request)
					if err == nil && !auth.Continue {
						return fmt.Errorf("renewal denied")
					}
					return err
				})
			}()
		}
		synctest.Wait()
		if err := loop.runOrdinaryCall(call); err != nil {
			t.Fatal(err)
		}
		for range slots {
			if err := <-renewed; err != nil {
				t.Fatal(err)
			}
		}
		if err := <-scaled; err != nil {
			t.Fatal(err)
		}
		if c.paused != nil || w.dispatched != 1 {
			t.Fatalf("expected fresh placement after renewals: paused=%v dispatched=%d", c.paused, w.dispatched)
		}
	})
}

func TestStartupExpiryWakesOwner(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 1)
		request := issueLocal(t, c, 0, 1)
		loop, stop := startOfferLoop(t, c)
		defer stop()
		time.Sleep(localStartupLifetime - time.Nanosecond)
		synctest.Wait()
		if err := loop.invoke(t.Context(), func(context.Context) error {
			if w.dispatched != 0 {
				return fmt.Errorf("hosted dispatched before local startup expiry")
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(time.Nanosecond)
		synctest.Wait()
		if !c.state.Leases[request.Runner].Local.Fenced || w.dispatched != 1 {
			t.Fatal("startup expiry did not fence and dispatch without another demand message")
		}
	})
}

func TestRejectedDispatchImmediateCleanupIsolatesHosted(t *testing.T) {
	c, w, _ := concurrentFixture(t, 0)
	w.dispatchErr = &apiError{422}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if !c.hostedDisabled || len(c.state.Leases) != 0 || len(w.runners) != 0 || w.secret != "" {
		t.Fatal("expected successful cleanup and hosted disablement")
	}
	c.device.pollNow(0)
	issueLocal(t, c, 0, 1)
	if w.dispatched != 1 {
		t.Fatal("unexpected hosted retry")
	}
}

func TestFenceContinuationReusesRecentActiveHostedStatus(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const hosted, local = 8, 8
		c, w, _ := multipleFallbackFixture(t, hosted+1)
		for range hosted {
			if _, err := c.HandleDesiredRunnerCount(t.Context(), hosted); err != nil {
				t.Fatal(err)
			}
		}
		for slot := range local {
			c.device.pollNow(slot)
			issueLocal(t, c, slot, hosted+slot+1)
		}
		time.Sleep(localStartupLifetime)
		w.assignedJobs = hosted + 1
		c.bootstrap = bootstrapLookup{w, func(ctx context.Context, id int64) (*workflowRun, error) {
			time.Sleep(time.Second)
			return w.getRun(ctx, id)
		}}
		loop := newCoordinatorLoop(t.Context(), c)
		loop.demandObserved, loop.desiredCount = true, hosted+1
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			t.Fatal(err)
		}
		beforeStatus := w.getCalls
		for i := 1; i <= local+1; i++ {
			if err := loop.redrive(); err != nil {
				t.Fatal(err)
			}
			if w.dispatched == hosted+1 {
				if reads := w.getCalls - beforeStatus; reads != hosted {
					t.Fatalf("made %d hosted lookups for %d active runs", reads, hosted)
				}
				return
			}
			select {
			case <-loop.capacityChanged:
			default:
				t.Fatal("missing fence continuation wake")
			}
		}
		t.Fatal("missing replacement")
	})
}

func TestHostedBackoffRechecksDemand(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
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
		if err := loop.invoke(t.Context(), func(context.Context) error {
			w.run.Status, w.run.Conclusion = "completed", "failure"
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if w.dispatched != 1 || !c.hostedBackoffActive() {
			t.Fatal("expected first failure to enter cooldown", w.dispatched)
		}
		if err := loop.invoke(t.Context(), func(context.Context) error {
			w.assignedJobs = 0
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(cleanupRetryDelay)
		synctest.Wait()
		if w.dispatched != 1 {
			t.Fatalf("dispatched with no live demand on cooldown expiry: dispatches=%d demand reads=%d", w.dispatched, w.demandCalls)
		}
	})
}

func TestStartupExpiryKeepsQueueWaitingWhenHostedBlocked(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 2)
		second := issueLocal(t, c, 1, 2)
		if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: second.Runner, RunnerID: c.state.Leases[second.Runner].RunnerID}); err != nil {
			t.Fatal(err)
		}
		c.hostedDisabled = true
		w.assignedJobs = 2
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		startLoops(t, cancel, []*coordinatorLoop{loop})
		// The stale callback immediately scales down the unstarted runner.
		if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		router.queue.pollNow(2)
		synctest.Wait()
		if !c.state.Leases[first.Runner].Local.Fenced || router.queue.pollNow(2) == nil {
			t.Fatalf("returning Mac capacity was ignored: refreshed=%d", w.demandCalls)
		}
	})
}

func TestReturningSlotRefreshesDemandAfterWait(t *testing.T) {
	c, w, _ := concurrentFixture(t, 0)
	c.hostedDisabled = true
	c.refreshDemand = true
	w.assignedJobs = 1
	for range 3 {
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
	}
	if w.demandCalls != 1 {
		t.Fatalf("waiting made %d demand reads", w.demandCalls)
	}
	w.assignedJobs = 0
	c.device.pollNow(0)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if len(c.state.Leases) != 0 || w.demandCalls != 3 {
		t.Fatal("returning capacity used stale demand")
	}
}

func TestConvertedOfferUsesHostedStartForBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
		desired := func(count int) {
			if _, err := c.HandleDesiredRunnerCount(t.Context(), count); err != nil {
				t.Fatal(err)
			}
		}
		fail := func() {
			w.run.Status, w.run.Conclusion = "completed", "failure"
			desired(1)
		}
		desired(1)
		fail()
		time.Sleep(time.Until(c.hostedBackoffUntil) + hostedMaximumBackoffDelay - 2*time.Second)
		c.device.pollNow(0)
		desired(1)
		if w.dispatched != 1 || c.device.pollNow(0) == nil {
			t.Fatalf("expected fresh local offer at %v", time.Now())
		}
		time.Sleep(offerLifetime)
		desired(1)
		if w.dispatched != 2 {
			t.Fatalf("expected hosted fallback after quiet interval, got %d dispatches", w.dispatched)
		}
		fail()
		if c.hostedBackoffDelay != cleanupRetryDelay {
			t.Fatalf("got %v cooldown, wanted %v", c.hostedBackoffDelay, cleanupRetryDelay)
		}
	})
}

func TestListenerObservesExpiredCooldownBeforeTimer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 1)
		request := issueLocal(t, c, 0, 1)
		if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: request.Runner, RunnerID: c.state.Leases[request.Runner].RunnerID}); err != nil {
			t.Fatal(err)
		}
		desired := func(count int) {
			if _, err := c.HandleDesiredRunnerCount(t.Context(), count); err != nil {
				t.Fatal(err)
			}
		}
		desired(2)
		w.run.Status, w.run.Conclusion = "completed", "failure"
		w.assignedJobs = 1
		desired(1)
		desired(1)
		if c.refreshDemand || c.refreshOnPlacement {
			t.Fatal("test did not reach satisfied queue during cooldown")
		}
		time.Sleep(time.Until(c.hostedBackoffUntil))
		// Both timer and callback can be ready. Exercise the branch that selects the callback.
		loop := newCoordinatorLoop(t.Context(), c)
		ret := make(chan error, 1)
		go func() { _, err := loop.HandleDesiredRunnerCount(t.Context(), 2); ret <- err }()
		if err := loop.runOrdinaryCall(<-loop.calls); err != nil {
			t.Fatal(err)
		}
		if err := <-ret; err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 1 {
			t.Fatalf("dispatched without live demand at cooldown expiry, dispatches=%d", w.dispatched)
		}
	})
}

func TestCleanupRetryDoesNotConsumeCapacityWake(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
		loop := newCoordinatorLoop(t.Context(), c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			t.Fatal(err)
		}
		loop.demandObserved, loop.desiredCount = true, 1
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		<-loop.capacityChanged
		w.run.Status, w.run.Conclusion = "completed", "startup_failure"
		w.deleteErr = &apiError{502}
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		time.Sleep(cleanupRetryDelay)
		c.device.pollNow(0)
		select {
		case <-loop.capacityChanged:
		default:
			t.Fatal("missing capacity wake")
		}
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		if c.device.slots[0].offer == nil {
			select {
			case <-loop.capacityChanged:
				if err := loop.redrive(); err != nil {
					t.Fatal(err)
				}
			default:
			}
		}
		if c.device.slots[0].offer == nil {
			t.Fatal("ready Mac capacity wake was consumed by failed hosted cleanup")
		}
	})
}

func TestDeferredHostedCleanupRegistersForReturningCapacity(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 0)
		loop := newCoordinatorLoop(t.Context(), c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			t.Fatal(err)
		}
		loop.demandObserved, loop.desiredCount = true, 1
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		<-loop.capacityChanged
		w.run.Status, w.run.Conclusion = "completed", "startup_failure"
		w.deleteErr = &apiError{502}
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		time.Sleep(cleanupRetryDelay)
		select {
		case <-loop.capacityChanged:
		default:
		}
		c.device.forget(c.state.Owner)
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		select {
		case <-loop.capacityChanged:
			if err := loop.redrive(); err != nil {
				t.Fatal(err)
			}
		default:
			t.Fatal("deferred cleanup consumed the placement turn")
		}
		c.device.pollNow(0)
		select {
		case <-loop.capacityChanged:
			if err := loop.redrive(); err != nil {
				t.Fatal(err)
			}
		default:
			t.Fatal("returning capacity did not wake the queue")
		}
		if c.device.slots[0].offer == nil {
			t.Fatal("expected a new local offer")
		}
	})
}

func TestRenewalGetsTurnBetweenSuccessfulFencePlacements(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 4)
		c.maxFallbackRunners = 2
		issued := make(map[string]deviceRequest)
		for slot := range 4 {
			req := issueLocal(t, c, slot, 4)
			issued[req.Runner] = req
		}
		names := c.names()
		for _, name := range names[:2] {
			c.state.Leases[name].Local.Expires = time.Now().Add(-time.Second)
		}
		w.assignedJobs = 4
		gate := fenceGate{w, c.state.Leases[names[0]].RunnerID, c.state.Leases[names[1]].RunnerID, make(chan struct{}), make(chan struct{})}
		c.bootstrap = gate
		loop := newCoordinatorLoop(t.Context(), c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			t.Fatal(err)
		}
		loop.demandObserved, loop.desiredCount = true, 4
		first := make(chan error, 1)
		go func() { first <- loop.redrive() }()
		<-gate.firstEntered
		renewed := make(chan error, 1)
		go func() {
			ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
			defer cancel()
			renewed <- loop.invokeRenewal(ctx, func(ctx context.Context) error {
				auth, err := c.renewDevice(ctx, issued[names[2]])
				if err == nil && !auth.Continue {
					err = fmt.Errorf("renewal denied")
				}
				return err
			})
		}()
		synctest.Wait()
		close(gate.releaseFirst)
		if err := <-first; err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 1 {
			t.Fatalf("expected first fence to dispatch its own hosted replacement, got %d", w.dispatched)
		}
		<-loop.capacityChanged // Both renewal and capacity wake are ready. Select the wake.
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		if w.dispatched != 2 {
			t.Fatalf("expected second fence to dispatch another replacement, got %d", w.dispatched)
		}
		if err := <-renewed; err != nil {
			t.Fatalf("renewal was queued before second fence: %v", err)
		}
	})
}

type slowFenceProbe struct {
	bootstrapAPI
	slow  int
	calls []int
}

func (p *slowFenceProbe) runnerBusy(ctx context.Context, repo string, id int) (bool, error) {
	p.calls = append(p.calls, id)
	if id == p.slow {
		time.Sleep(30 * time.Second)
	}
	return p.bootstrapAPI.runnerBusy(ctx, repo, id)
}

type slowFenceRemove struct {
	runnerAPI
	slow int64
}

func (r slowFenceRemove) RemoveRunner(ctx context.Context, id int64) error {
	if id == r.slow {
		<-ctx.Done()
		return ctx.Err()
	}
	return r.runnerAPI.RemoveRunner(ctx, id)
}

func TestSlowFenceDeadlineWakesSibling(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		for slot := range 2 {
			issueLocal(t, c, slot, 2)
		}
		names := c.names()
		for _, name := range names {
			c.state.Leases[name].Local.Expires = time.Now().Add(-time.Second)
		}
		w.assignedJobs = 1
		first := c.state.Leases[names[0]].RunnerID
		probe := &slowFenceProbe{bootstrapAPI: w, slow: first}
		c.bootstrap = probe
		c.runners = slowFenceRemove{runnerAPI: w, slow: int64(first)}
		loop := newCoordinatorLoop(t.Context(), c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			t.Fatal(err)
		}
		loop.demandObserved, loop.desiredCount = true, 1
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		if len(probe.calls) != 1 || probe.calls[0] != first {
			t.Fatal("unexpected probe sequence", probe.calls)
		}
		select {
		case <-loop.capacityChanged:
			if err := loop.redrive(); err != nil {
				t.Fatal(err)
			}
			if !c.state.Leases[names[1]].Local.Fenced {
				t.Fatal("sibling did not fence")
			}
		default:
			t.Fatalf("sibling is ready, but no continuation; retry in %v", time.Until(c.fenceRetryAt[names[0]]))
		}
	})
}

func TestQueuedStartPrecedesRenewal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 1)
		request := issueLocal(t, c, 0, 1)
		lease := c.state.Leases[request.Runner]
		lease.Local.Expires = time.Now().Add(time.Second)
		w.busy = false // GitHub's busy read is lagging its delivered start event.
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- loop.run() }()
		gate, blocked := make(chan struct{}), make(chan struct{})
		go func() {
			_ = loop.invoke(t.Context(), func(context.Context) error {
				close(blocked)
				<-gate
				return nil
			})
		}()
		<-blocked
		started := make(chan error, 1)
		go func() {
			started <- loop.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: lease.Name, RunnerID: lease.RunnerID})
		}()
		synctest.Wait() // start callback is already waiting for the owner
		renewal := make(chan bool, 1)
		go func() {
			var auth *deviceAuthorization
			err := router.invokeRenewal(t.Context(), request, func(ctx context.Context, c *coordinator) error {
				var err error
				auth, err = c.renewDevice(ctx, request)
				return err
			})
			renewal <- err == nil && auth.Continue
		}()
		synctest.Wait()
		time.Sleep(time.Second)
		close(gate)
		good := <-renewal
		startErr := <-started
		cancel()
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if startErr != nil {
			t.Fatal(startErr)
		}
		if !good {
			t.Fatal("later renewal overtook an already queued JobStarted and revoked the lease")
		}
	})
}

type blockedPlacementDemand struct {
	runnerAPI
	entered, release chan struct{}
}

func (b blockedPlacementDemand) GetRunnerScaleSetByID(ctx context.Context, id int) (*scaleset.RunnerScaleSet, error) {
	select {
	case b.entered <- struct{}{}:
	default:
	}
	select {
	case <-b.release:
		return b.runnerAPI.GetRunnerScaleSetByID(ctx, id)
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func TestAdditionalIdleSlotServesAnotherQueueDuringDemandRead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		router, loops, worlds := routerFixture(t, false)
		first, second := loops[0], loops[1]
		if _, err := first.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		blocked := blockedPlacementDemand{worlds[0], make(chan struct{}, 1), make(chan struct{})}
		defer close(blocked.release)
		if err := first.invoke(t.Context(), func(context.Context) error {
			worlds[0].assignedJobs = 1
			first.worker.runners = blocked
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		router.queue.pollNow(0)
		router.queue.pollNow(1)
		synctest.Wait()
		select {
		case <-blocked.entered:
			t.Log("FIFO head blocked on returning-capacity demand read")
		default:
			t.Fatal("expected demand check")
		}
		if _, err := second.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		for slot := range 2 {
			if offer := router.queue.pollNow(slot); offer != nil && offer.Owner == second.worker.state.Owner {
				return
			}
		}
		t.Fatalf("second queue received no local offer; hosted dispatches=%d", worlds[1].dispatched)
	})
}

func TestRateLimitedDispatchAllowsHostedRetry(t *testing.T) {
	c, w, _ := concurrentFixture(t, 0)
	w.dispatchErr = &apiError{429}
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	if c.hostedDisabled || !c.hostedBackoffActive() || len(c.state.Leases) != 0 {
		t.Fatal("expected a cleaned registration and a temporary cooldown")
	}
}

func TestSelectedAcceptanceRunsBeforeLaterLeaseEvent(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, _, _ := concurrentFixture(t, 1)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		request := requestFor(c.device.pollNow(0))
		loop := newCoordinatorLoop(t.Context(), c)
		accepted := make(chan error, 1)
		go func() {
			accepted <- loop.invoke(t.Context(), func(ctx context.Context) error { _, err := c.acceptDevice(ctx, request); return err })
		}()
		call := <-loop.calls
		finished := make(chan error, 1)
		go func() {
			finished <- loop.invokeRenewal(t.Context(), func(context.Context) error { time.Sleep(2 * offerLifetime); return nil })
		}()
		synctest.Wait()
		if err := loop.runOrdinaryCall(call); err != nil {
			t.Fatal(err)
		}
		err := <-accepted
		select {
		case queued := <-loop.renewals:
			_ = loop.runCall(queued)
		default:
		}
		<-finished
		if err != nil {
			t.Fatal(err)
		}
	})
}

func TestCooldownCrossedDuringHostedReadRequiresFreshDemand(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := multipleFallbackFixture(t, 2)
		if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
			t.Fatal(err)
		}
		w.assignedJobs = 1
		c.refreshDemand = false
		c.hostedBackoffUntil = time.Now().Add(time.Second)
		c.bootstrap = bootstrapLookup{w, func(ctx context.Context, id int64) (*workflowRun, error) {
			time.Sleep(2 * time.Second)
			return w.getRun(ctx, id)
		}}
		for range 2 {
			if _, err := c.HandleDesiredRunnerCount(t.Context(), 2); err != nil {
				t.Fatal(err)
			}
		}
		if w.dispatched != 1 || w.demandCalls == 0 {
			t.Fatalf("dispatches=%d demand reads=%d", w.dispatched, w.demandCalls)
		}
	})
}

func TestFirstFenceObservesAlreadyQueuedJobStart(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 2)
		sibling := issueLocal(t, c, 1, 2)
		lease := c.state.Leases[first.Runner]
		lease.Local.Expires = time.Now().Add(-time.Second)
		w.busy = false
		w.assignedJobs = 2
		loop := newCoordinatorLoop(t.Context(), c)
		loop.demandObserved, loop.desiredCount = true, 2
		events := make(chan error, maximumAssignments+1)
		for range maximumAssignments {
			go func() {
				events <- loop.invokeRenewal(t.Context(), func(ctx context.Context) error {
					_, err := c.renewDevice(ctx, sibling)
					return err
				})
			}()
		}
		synctest.Wait()
		go func() {
			events <- loop.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerID: lease.RunnerID, RunnerName: first.Runner})
		}()
		synctest.Wait()
		if err := loop.redrive(); err != nil {
			t.Fatal(err)
		}
		select {
		case queued := <-loop.jobEvents:
			_ = loop.runCall(queued)
		default:
		}
		for range maximumAssignments + 1 {
			if err := <-events; err != nil {
				t.Fatal(err)
			}
		}
		if c.state.Leases[first.Runner].Local.Fenced || w.dispatched != 0 {
			t.Fatal("started runner was replaced")
		}
	})
}
