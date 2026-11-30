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
				renewed <- loop.submit(ctx, loop.renewals, func(ctx context.Context) error {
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
		c.fenceContinuation = true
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
		if err := loop.runCall(call); err != nil {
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
	if len(c.state.Leases) != 0 || w.demandCalls != 2 {
		t.Fatal("returning capacity used stale demand")
	}
}
