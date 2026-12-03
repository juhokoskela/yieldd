package main

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestFenceAndOfferConversion(t *testing.T) {
	t.Run("expired_unstarted_fences_and_overflows", func(t *testing.T) {
		c, w, store, req := localFixture(t)
		mustAccept(t, c, req)
		c.device.slots[0].availableUntil = time.Time{}
		expireLocal(c, req.Runner, time.Minute)
		w.assignedJobs = 1
		mustf(t, mustDemand(t, c, 1) == 2 && w.dispatched == 1, "expected quarantined local + hosted overflow")
		l := c.state.Leases[req.Runner]
		must(t, l != nil && c.device.slots[0].owner == c.state.Owner && l.Local.Fenced, "quarantine or fence lost")
		must(t, mustLoad(t, store, c.state.Config).Leases[req.Runner].Local.Fenced, "fenced flag not persisted")
		mustJobStarted(t, c, req.Runner, l.RunnerID, 55555)
		must(t, !mustRenew(t, c, req).Continue, "fenced runner renewed after delayed JobStarted")
	})

	t.Run("idle_busy_check_does_not_rearm_fast_path", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		mustAccept(t, c, req)
		mustJobStarted(t, c, req.Runner, singleLease(c.state).RunnerID, 12345)
		c.busyConfirmedAt[req.Runner] = time.Now().Add(-busyCheckInterval - time.Second)
		w.busy = false
		for range 2 {
			_, err := c.renewDevice(t.Context(), req)
			assertDevErr(t, err, http.StatusServiceUnavailable)
		}
		busyCalls := 0
		w.onRunnerBusy = func(context.Context, string, int) (bool, error) { busyCalls++; return w.busy, nil }
		w.busy = true
		must(t, mustRenew(t, c, req).Continue && busyCalls == 1, "busy renew did not rearm cache")
		must(t, mustRenew(t, c, req).Continue && busyCalls == 1, "expected cached renew")
	})

	for _, busy := range []bool{false, true} {
		t.Run("offer_conversion_fences/"+map[bool]string{false: "idle", true: "busy"}[busy], func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			slot0, offer1 := issuedWithSiblingOffer(t, c, 1)
			expireLocal(c, slot0.Runner, time.Minute)
			expireLocal(c, offer1.Runner, time.Second)
			w.busy, w.assignedJobs = busy, 1
			mustDemand(t, c, 1)
			if busy {
				must(t, w.dispatched == 0 && c.state.Leases[slot0.Runner].Local.JobStarted, "busy runner mishandled")
			} else {
				must(t, c.state.Leases[slot0.Runner].Local.Fenced && w.dispatched == 1, "expected fence + dispatch")
			}
		})
	}

	for _, tc := range []struct {
		name  string
		setup func(*fakeWorld)
		reset func(*fakeWorld)
	}{
		{"busy_502", func(w *fakeWorld) { w.onRunnerBusy = busyErr(&apiError{502}) }, func(w *fakeWorld) { w.onRunnerBusy = nil }},
		{"remove_500", func(w *fakeWorld) {
			w.onRemoveRunner = func(context.Context, int64) error { return errors.New("unexpected status code: 500") }
		}, func(w *fakeWorld) { w.onRemoveRunner = nil }},
	} {
		t.Run("transient_fence_retry/"+tc.name, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			mustAccept(t, c, req)
			c.device.slots[0].availableUntil = time.Time{}
			expireLocal(c, req.Runner, time.Minute)
			w.assignedJobs = 1
			tc.setup(w)
			mustDemand(t, c, 1)
			must(t, c.paused == nil && !c.fenceRetryAt[req.Runner].IsZero() && w.dispatched == 0, "expected retry without pause")
			tc.reset(w)
			c.fenceRetryAt[req.Runner] = time.Now().Add(-time.Second)
			mustDemand(t, c, 1)
			must(t, c.paused == nil && w.dispatched == 1 && c.state.Leases[req.Runner].Local.Fenced && c.fenceRetryAt[req.Runner].IsZero(), "recovery failed")
		})
	}

	t.Run("zero_demand_offer_conversion", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		slot0, offer1 := issuedWithSiblingOffer(t, c, 1)
		expireLocal(c, slot0.Runner, time.Minute)
		expireLocal(c, offer1.Runner, time.Second)
		w.busy, w.assignedJobs = false, 0
		mustDemand(t, c, 1)
		must(t, !c.state.Leases[slot0.Runner].Local.Fenced && w.dispatched == 0 && c.state.Leases[offer1.Runner] == nil, "unexpected fence or dispatch")

		c2, w2, _, req := localFixture(t)
		expireLocal(c2, req.Runner, time.Second)
		w2.assignedJobs = 0
		mustDemand(t, c2, 1)
		must(t, w2.dispatched == 0 && c2.state.Leases[req.Runner] == nil, "lone expired offer dispatched or retained")
	})

	t.Run("busy_cleanup_orderings_no_hosted", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		mustAccept(t, c, req)
		w.busy, w.assignedJobs = true, 1
		mustComplete(t, c, req)
		must(t, c.state.Leases[req.Runner].Local.JobStarted, "busy completion did not persist JobStarted")
		mustDemand(t, c, 1)
		must(t, w.dispatched == 0, "spawned hosted")

		c2, w2, _ := concurrentFixture(t, 2)
		slot0 := issueLocal(t, c2, 0, 1)
		mustJobStarted(t, c2, slot0.Runner, c2.state.Leases[slot0.Runner].RunnerID, 0)
		mustDemand(t, c2, 2)
		offer1 := mustOffer(t, c2.device, 1)
		w2.busy, w2.assignedJobs = true, 1
		mustComplete(t, c2, slot0)
		expireLocal(c2, offer1.Runner, time.Second)
		mustDemand(t, c2, 1)
		must(t, w2.dispatched == 0 && c2.state.Leases[offer1.Runner] == nil, "surplus offer converted or retained")
	})

	t.Run("lost_fence_response_and_backward_clock", func(t *testing.T) {
		c, w, store, req := localFixture(t)
		mustAccept(t, c, req)
		c.device.slots[0].availableUntil = time.Time{}
		expireLocal(c, req.Runner, time.Minute)
		w.assignedJobs = 1
		w.onRemoveRunner = func(context.Context, int64) error { return context.DeadlineExceeded }
		mustDemand(t, c, 1)
		must(t, c.state.Leases[req.Runner].Local.FenceIntent && mustLoad(t, store, c.state.Config).Leases[req.Runner].Local.FenceIntent, "FenceIntent not durable")
		mustJobStarted(t, c, req.Runner, c.state.Leases[req.Runner].RunnerID, 77777)
		w.busy = false
		must(t, !mustRenew(t, c, req).Continue, "pending-fence runner renewed")
		w.onRemoveRunner = nil
		c.fenceRetryAt[req.Runner] = time.Now().Add(-time.Second)
		mustDemand(t, c, 1)
		l := c.state.Leases[req.Runner].Local
		must(t, l.Fenced && !l.FenceIntent && w.dispatched == 1, "fence completion failed")

		c2, w2, _, req2 := localFixture(t)
		mustAccept(t, c2, req2)
		c2.device.slots[0].availableUntil = time.Time{}
		l2 := c2.state.Leases[req2.Runner]
		l2.Local.FenceIntent, l2.Local.Expires = true, time.Now().Add(5*time.Minute)
		w2.assignedJobs = 1
		must(t, !l2.countsAsSupply(), "FenceIntent lease must not count as supply")
		mustDemand(t, c2, 1)
		must(t, c2.state.Leases[req2.Runner].Local.Fenced && w2.dispatched == 1, "backward clock blocked FenceIntent")
	})

	t.Run("fence_deadline_preserves_retry", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		slot0, offer1 := issuedWithSiblingOffer(t, c, 1)
		expireLocal(c, slot0.Runner, time.Minute)
		expireLocal(c, offer1.Runner, time.Second)
		w.assignedJobs = 1
		ctx, cancel := context.WithDeadline(t.Context(), time.Now().Add(20*time.Millisecond))
		defer cancel()
		w.onRemoveRunner = func(ctx context.Context, _ int64) error { <-ctx.Done(); return ctx.Err() }
		_, err := c.HandleDesiredRunnerCount(ctx, 1)
		noErr(t, err)
		must(t, c.paused == nil && !c.fenceRetryAt[slot0.Runner].IsZero(), "expected retryable backoff")
		w.onRemoveRunner = nil
		c.fenceRetryAt[slot0.Runner] = time.Now().Add(-time.Second)
		mustDemand(t, c, 1)
		must(t, c.paused == nil && w.dispatched == 1, "expected recovery after deadline")
	})
}

func TestAsyncLocalCleanupAndInconclusiveBusy(t *testing.T) {
	t.Run("busy_and_job_still_running_no_pause_or_hosted", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		mustAccept(t, c, req)
		w.onRunnerBusy = busyErr(&apiError{503})
		_ = c.completeDevice(t.Context(), req)
		must(t, c.state.Leases[req.Runner].CleanupIntent, "CleanupIntent missing")
		w.onRunnerBusy, w.busy, w.assignedJobs = nil, true, 1
		mustDemand(t, c, 1)
		must(t, c.state.Leases[req.Runner].Local.JobStarted && w.dispatched == 0 && c.paused == nil, "unexpected state")

		c2, w2, _, req2 := localFixture(t)
		mustAccept(t, c2, req2)
		w2.busy, w2.assignedJobs = false, 1
		w2.onRemoveRunner = func(context.Context, int64) error { return scaleset.JobStillRunningError }
		mustComplete(t, c2, req2)
		must(t, c2.state.Leases[req2.Runner].Local.JobStarted, "JobStillRunningError did not persist JobStarted")
		mustDemand(t, c2, 1)
		must(t, c2.paused == nil && w2.dispatched == 0, "unexpected pause or dispatch")

		c3, w3, _, req3 := localFixture(t)
		mustAccept(t, c3, req3)
		id := singleLease(c3.state).RunnerID
		mustJobStarted(t, c3, req3.Runner, id, 0)
		w3.busy, w3.assignedJobs = true, 1
		mustComplete(t, c3, req3)
		mustDemand(t, c3, 1)
		must(t, w3.dispatched == 0, "busy cleanup triggered phantom overflow")
		mustJobCompleted(t, c3, req3.Runner, id, 0, "canceled")
		w3.busy, w3.assignedJobs = false, 0
		mustDemand(t, c3, 0)
		must(t, len(c3.state.Leases) == 0, "completed cleanup lease remained")
	})

	t.Run("sdk_500_retries_and_inconclusive_503_retains_supply", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		mustAccept(t, c, req)
		w.busy, w.assignedJobs = true, 1
		mustComplete(t, c, req)
		w.busy = false
		w.onRemoveRunner = func(context.Context, int64) error { return errors.New("unexpected status code: 500") }
		c.cleanupRetry[req.Runner] = leaseRetry{until: time.Now().Add(-time.Second)}
		mustDemand(t, c, 1)
		must(t, c.paused == nil, "async SDK 500 paused queue", c.paused)
		w.onRemoveRunner = nil
		c.cleanupRetry[req.Runner] = leaseRetry{until: time.Now().Add(-time.Second)}
		mustDemand(t, c, 0)
		must(t, len(c.state.Leases) == 0 && c.paused == nil, "cleanup did not finish")

		c2, w2, _, req2 := localFixture(t)
		mustAccept(t, c2, req2)
		c2.device.slots[0].availableUntil = time.Time{}
		w2.busy, w2.assignedJobs, w2.onRunnerBusy = true, 1, busyErr(&apiError{503})
		_ = c2.completeDevice(t.Context(), req2)
		mustDemand(t, c2, 1)
		must(t, w2.dispatched == 0, "inconclusive busy cleanup dispatched phantom hosted")
	})

	t.Run("event_loop_retry_spacing_and_startup_protection", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			mustAccept(t, c, req)
			w.busy = true
			mustComplete(t, c, req)
			w.busy = false
			var mu sync.Mutex
			var attempts []time.Time
			w.onRemoveRunner = func(context.Context, int64) error {
				mu.Lock()
				attempts = append(attempts, time.Now())
				mu.Unlock()
				return errors.New("sdk 500 internal error")
			}
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			for range 3 {
				time.Sleep(cleanupRetryDelay)
				synctest.Wait()
			}
			mu.Lock()
			assertSpaced(t, attempts, 3, cleanupRetryDelay)
			mu.Unlock()
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			mustAccept(t, c, req)
			w.busy = true
			mustComplete(t, c, req)
			c.demandUnavailable = true
			loop, _ := startLoop(t, c)
			time.Sleep(cleanupRetryDelay)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, c.cleanupRetry[req.Runner].until.After(time.Now().Add(cleanupRetryDelay)), "startup redrive did not advance busy backoff")
				return nil
			})
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			mustAccept(t, c, req)
			w.busy = true
			mustComplete(t, c, req)
			time.Sleep(cleanupRetryDelay)
			w.busy = false
			w.onRemoveRunner = func(ctx context.Context, _ int64) error { <-ctx.Done(); return ctx.Err() }
			ctx, cancel := context.WithTimeout(t.Context(), 60*time.Second)
			defer cancel()
			_, err := c.HandleDesiredRunnerCount(ctx, 0)
			noErr(t, err)
			must(t, c.paused == nil && c.state.Leases[req.Runner].CleanupIntent && c.cleanupRetry[req.Runner].until.After(time.Now()), "retry lost")
			w.onRemoveRunner = nil
			time.Sleep(time.Until(c.cleanupRetry[req.Runner].until))
			must(t, mustDemand(t, c, 0) == 0, "cleanup did not finish")
		})
	})

	for _, cleanupFirst := range []bool{true, false} {
		t.Run("inconclusive_blocks_sibling/"+map[bool]string{true: "cleanup_first", false: "offer_first"}[cleanupFirst], func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issued, offer := issuedWithSiblingOffer(t, c, 2)
			il, ol := c.state.Leases[issued.Runner], c.state.Leases[offer.Runner]
			delete(c.state.Leases, issued.Runner)
			delete(c.state.Leases, offer.Runner)
			low, high := "yieldd-bootstrap-00000000-0000-4000-8000-000000000001", "yieldd-bootstrap-ffffffff-ffff-4000-8000-ffffffffffff"
			if cleanupFirst {
				il.Name, ol.Name = low, high
			} else {
				ol.Name, il.Name = low, high
			}
			c.state.Leases[il.Name], c.state.Leases[ol.Name] = il, ol
			il.CleanupIntent, il.Local.JobStarted = true, false
			ol.Local.Expires = time.Now().Add(-time.Second)
			w.busy, w.assignedJobs, w.onRunnerBusy = true, 1, busyErr(&apiError{503})
			mustDemand(t, c, 1)
			must(t, w.dispatched == 0, "inconclusive cleanup allowed sibling conversion")
		})
	}

	t.Run("inconclusive_spacing_and_fresh_sibling_accept", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issued, offer := issuedWithSiblingOffer(t, c, 2)
			c.state.Leases[issued.Runner].CleanupIntent, c.state.Leases[issued.Runner].Local.JobStarted = true, false
			expireLocal(c, offer.Runner, time.Second)
			w.busy, w.assignedJobs = true, 1
			var mu sync.Mutex
			var attempts []time.Time
			w.onRunnerBusy = func(context.Context, string, int) (bool, error) {
				mu.Lock()
				attempts = append(attempts, time.Now())
				mu.Unlock()
				return false, &apiError{503}
			}
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			for range 2 {
				time.Sleep(cleanupRetryDelay)
				synctest.Wait()
			}
			mu.Lock()
			must(t, w.dispatched == 0, "unexpected dispatch")
			assertSpaced(t, attempts, 3, cleanupRetryDelay)
			mu.Unlock()
		})
		c, w, _ := concurrentFixture(t, 2)
		issued, offer := issuedWithSiblingOffer(t, c, 2)
		c.state.Leases[issued.Runner].CleanupIntent, c.state.Leases[issued.Runner].Local.JobStarted = true, false
		w.busy, w.assignedJobs, w.onRunnerBusy = true, 2, busyErr(&apiError{503})
		mustDemand(t, c, 2)
		must(t, c.demandRetryAt.IsZero(), "inconclusive cleanup set demandRetryAt")
		mustAccept(t, c, requestFor(offer))
	})

	t.Run("uncertain_cleanup_reserves_only_own_job_and_accept_guard", func(t *testing.T) {
		c, w, store := concurrentFixture(t, 3)
		reqs := issueSlots(t, c, 2, 2)
		w.onRunnerBusy = busyErr(&apiError{503})
		for _, req := range reqs {
			must(t, c.completeDevice(t.Context(), req) != nil, "expected busy lookup failure")
		}
		c.state, w.assignedJobs = mustLoad(t, store, c.state.Config), 3
		mustDemand(t, c, 3)
		offer := mustOffer(t, c.device, 2)
		w.assignedJobs = 2
		_, err := c.acceptDevice(t.Context(), requestFor(offer))
		must(t, err != nil, "accepted offer without excess demand")

		c2, w2, _ := concurrentFixture(t, 3)
		reqs2 := issueSlots(t, c2, 2, 3)
		mustDemand(t, c2, 3)
		offer2 := mustOffer(t, c2.device, 2)
		c2.state.Leases[reqs2[0].Runner].CleanupIntent = true
		expireLocal(c2, reqs2[1].Runner, time.Second)
		w2.assignedJobs = 2
		_, err = c2.acceptDevice(t.Context(), requestFor(offer2))
		assertDevErr(t, err, 410)
		must(t, len(w2.runners) == 2, "registered unexpected runner")
		w2.assignedJobs = 3
		mustAccept(t, c2, requestFor(offer2))
	})

	t.Run("final_cleanup_save_consumes_callback_budget", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, store := concurrentFixture(t, 2)
			reqs := issueSlots(t, c, 2, 2)
			c.state.Leases[reqs[0].Runner].CleanupIntent, w.assignedJobs = true, 1
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			c.save = func(s *state) error {
				if s.Leases[reqs[0].Runner] == nil {
					<-ctx.Done()
				}
				return store.save(s)
			}
			_, err := c.HandleDesiredRunnerCount(ctx, 1)
			noErr(t, err)
			must(t, c.paused == nil && c.state.Leases[reqs[0].Runner] == nil && c.state.Leases[reqs[1].Runner] != nil && c.demandRetryAt.After(time.Now()), "expected fresh turn after cleanup")
		})
	})
}

func TestHostedBackoffAndAvailability(t *testing.T) {
	t.Run("hosted_failure_backs_off_without_blocking_local", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 1)
		c.device.slots[0].availableUntil = time.Time{}
		mustDemand(t, c, 1)
		must(t, w.dispatched == 1, "expected initial hosted dispatch")
		finishRun(w.run, "failure")
		mustDemand(t, c, 1)
		must(t, c.paused == nil && c.hostedBackoffActive(), "expected hosted-only backoff")
		c.device.pollNow(0)
		mustDemand(t, c, 1)
		mustOffer(t, c.device, 0)
	})

	t.Run("availability_invalidation_and_long_poll_wake", func(t *testing.T) {
		c, _, _ := concurrentFixture(t, 3)
		mustDemand(t, c, 1)
		expireLocal(c, mustOffer(t, c.device, 0).Runner, time.Second)
		mustDemand(t, c, 1)
		for slot := 1; slot < 3; slot++ {
			must(t, !c.device.slotIdle(slot), "slot remained advertised", slot)
		}

		c2, _, _ := concurrentFixture(t, 0)
		router := mustRouter(t, newCoordinatorLoop(t.Context(), c2))
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan error, 1)
		go func() { _, err := router.poll(ctx, deviceRequest{DeviceID: testDevice, Slot: 0}); done <- err }()
		waitUntil(t, func() bool { return router.queue.slotIdle(0) }, "poll never advertised slot")
		cancel()
		must(t, <-done != nil && !router.queue.slotIdle(0), "disconnected poll retained availability")

		c3, _, _ := concurrentFixture(t, 0)
		router3 := mustRouter(t, newCoordinatorLoop(t.Context(), c3))
		c3.device.pollNow(0)
		req := issueLocal(t, c3, 0, 1)
		ctx3, cancel3 := context.WithCancel(t.Context())
		defer cancel3()
		done3 := make(chan *deviceOffer, 1)
		go func() { o, _ := router3.poll(ctx3, deviceRequest{DeviceID: testDevice, Slot: 0}); done3 <- o }()
		waitUntil(t, func() bool {
			router3.queue.mu.Lock()
			defer router3.queue.mu.Unlock()
			return router3.queue.slots[0].polling
		}, "poll never became active")
		mustComplete(t, c3, req)
		must(t, router3.queue.slotIdle(0), "slot not claimable after async cleanup")
		cancel3()
		<-done3

		c4, _, _ := concurrentFixture(t, 1)
		q := c4.device
		q.setPolling(0, true)
		q.expireAllAvailability()
		q.pollNow(0)
		must(t, !q.canClaim(c4.state.Owner), "invalidated poll republished")
		q.setPolling(0, false)
		q.pollNow(0)
		must(t, q.canClaim(c4.state.Owner), "fresh poll did not restore availability")
	})

	t.Run("renew_includes_run_id_and_skips_busy_reads", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		mustAccept(t, c, req)
		busyCalls := 0
		w.onRunnerBusy = func(context.Context, string, int) (bool, error) { busyCalls++; return w.busy, nil }
		mustJobStarted(t, c, req.Runner, singleLease(c.state).RunnerID, 987654321)
		auth := mustRenew(t, c, req)
		must(t, auth.Continue && auth.WorkflowRunID == 987654321 && busyCalls == 0, auth, busyCalls)
	})

	for _, phase := range []string{"expired", "declined"} {
		t.Run("retired_offer_wakes_sibling/"+phase, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			wake := make(chan struct{}, 1)
			c.device.wake, w.assignedJobs = map[string]chan struct{}{c.state.Owner: wake}, 1
			mustDemand(t, c, 1)
			offer := mustOffer(t, c.device, 0)
			c.device.clearAvailability(1)
			if phase == "declined" {
				noErr(t, c.declineDevice(requestFor(offer)))
			} else {
				expireLocal(c, offer.Runner, time.Second)
			}
			c.hostedBackoffUntil = time.Now().Add(time.Minute)
			mustDemand(t, c, 1)
			drainWake(wake)
			c.device.pollNow(1)
			recvWake(t, wake, "fresh sibling capacity did not wake queue")
			mustDemand(t, c, 1)
			mustOffer(t, c.device, 1)
		})
	}

	for _, tc := range []struct {
		name  string
		setup func(*fakeWorld)
		after func(*coordinator, *fakeWorld)
	}{
		{"startup_failure", func(*fakeWorld) {}, func(c *coordinator, w *fakeWorld) { finishRun(w.run, "startup_failure"); mustDemand(t, c, 1) }},
		{"rejected_dispatch", func(w *fakeWorld) { w.dispatchErr = &apiError{422} }, func(*coordinator, *fakeWorld) {}},
	} {
		t.Run("terminal_hosted_keeps_hybrid_open/"+tc.name, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 0)
			tc.setup(w)
			mustDemand(t, c, 1)
			tc.after(c, w)
			must(t, c.hostedDisabled && len(c.state.Leases) == 0 && len(w.runners) == 0 && w.secret == "", "hosted not cleaned/disabled")
			c.device.pollNow(0)
			issueLocal(t, c, 0, 1)
			must(t, w.dispatched == 1, "retried disabled hosted provisioning")
		})
	}

	for _, conclusion := range []string{"startup_failure", "rejected"} {
		t.Run("hybrid_cleanup_retry_allows_local/"+conclusion, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 1)
				issueLocal(t, c, 0, 1)
				w.assignedJobs = 2
				if conclusion == "rejected" {
					w.dispatchErr, w.lookupErr = &apiError{422}, fmt.Errorf("lookup unavailable")
				}
				mustDemand(t, c, 2)
				if conclusion == "startup_failure" {
					finishRun(w.run, conclusion)
					w.deleteErr = &apiError{502}
					mustDemand(t, c, 2)
				}
				w.deleteErr, w.lookupErr = nil, nil
				time.Sleep(cleanupRetryDelay)
				mustDemand(t, c, 2)
				must(t, c.hostedDisabled && len(c.state.Leases) == 1, "hosted cleanup did not finish")
				c.device.pollNow(1)
				mustDemand(t, c, 2)
				mustOffer(t, c.device, 1)
			})
		})
	}

	t.Run("rate_limited_cleanup_honors_deadline", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 0)
			until := time.Now().Add(3 * time.Minute)
			rl := &rateLimitError{&apiError{403}, until}
			w.dispatchErr, w.deleteErr = rl, rl
			mustDemand(t, c, 1)
			name := c.names()[0]
			w.deleteErr = nil
			time.Sleep(cleanupRetryDelay)
			mustDemand(t, c, 1)
			must(t, c.state.Leases[name] != nil, "cleanup retried before provider deadline")
			time.Sleep(time.Until(until))
			mustDemand(t, c, 1)
			must(t, c.state.Leases[name] == nil, "cleanup did not resume at deadline")
		})
	})

	for _, tc := range []struct {
		name string
		err  error
	}{{"immediate", nil}, {"after_timeout", context.DeadlineExceeded}} {
		t.Run("retired_offer_requires_fresh_demand/"+tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 1)
				c.device.pollNow(0)
				mustDemand(t, c, 1)
				mustOffer(t, c.device, 0)
				time.Sleep(offerLifetime)
				w.assignedJobs = 0
				if tc.err != nil {
					w.demandErr = tc.err
					mustDemand(t, c, 1)
					must(t, !c.demandRetryAt.IsZero(), "expected demand retry")
					time.Sleep(time.Until(c.demandRetryAt))
					w.demandErr = nil
				}
				for range 3 {
					reads := w.demandCalls
					mustDemand(t, c, 1)
					must(t, len(c.state.Leases) == 0 && w.dispatched == 0 && w.demandCalls > reads, "stale demand survived")
				}
			})
		})
	}

	t.Run("backoff_progression_overlap_conversion_and_rechecks", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 0)
			for attempt := range 9 {
				mustDemand(t, c, 1)
				must(t, w.dispatched == attempt+1, "missing dispatch")
				finishRun(w.run, "failure")
				mustDemand(t, c, 1)
				must(t, c.hostedBackoffDelay == min(cleanupRetryDelay<<attempt, hostedMaximumBackoffDelay), c.hostedBackoffDelay)
				time.Sleep(time.Until(c.hostedBackoffUntil))
			}
			time.Sleep(hostedMaximumBackoffDelay)
			mustDemand(t, c, 1)
			finishRun(w.run, "failure")
			mustDemand(t, c, 1)
			must(t, c.hostedBackoffDelay == cleanupRetryDelay, "quiet interval did not reset backoff")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			c.lastHostedFailure, c.hostedBackoffDelay = time.Now(), hostedMaximumBackoffDelay
			c.hostedBackoffUntil = time.Now().Add(hostedMaximumBackoffDelay)
			time.Sleep(hostedMaximumBackoffDelay)
			mustDemand(t, c, 1)
			first := w.run
			time.Sleep(hostedMaximumBackoffDelay)
			mustDemand(t, c, 2)
			must(t, w.dispatched == 2, "expected two overlapping attempts")
			finishRun(first, "failure")
			mustDemand(t, c, 2)
			must(t, c.hostedBackoffDelay == hostedMaximumBackoffDelay, "active attempts reset cooldown")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 0)
			fail := func() { finishRun(w.run, "failure"); mustDemand(t, c, 1) }
			mustDemand(t, c, 1)
			fail()
			time.Sleep(time.Until(c.hostedBackoffUntil) + hostedMaximumBackoffDelay - 2*time.Second)
			c.device.pollNow(0)
			mustDemand(t, c, 1)
			must(t, w.dispatched == 1, "expected local offer")
			mustOffer(t, c.device, 0)
			time.Sleep(offerLifetime)
			mustDemand(t, c, 1)
			must(t, w.dispatched == 2, "expected hosted fallback")
			fail()
			must(t, c.hostedBackoffDelay == cleanupRetryDelay, "wrong converted cooldown")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 0)
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			mustInvoke(t, loop, func(context.Context) error { finishRun(w.run, "failure"); return nil })
			mustLoopDemand(t, loop, 1)
			synctest.Wait()
			must(t, w.dispatched == 1 && c.hostedBackoffActive(), "expected cooldown")
			mustInvoke(t, loop, func(context.Context) error { w.assignedJobs = 0; return nil })
			time.Sleep(cleanupRetryDelay)
			synctest.Wait()
			must(t, w.dispatched == 1, "dispatched with no live demand")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 1)
			req := issueLocal(t, c, 0, 1)
			mustJobStarted(t, c, req.Runner, c.state.Leases[req.Runner].RunnerID, 0)
			mustDemand(t, c, 2)
			finishRun(w.run, "failure")
			w.assignedJobs = 1
			demandN(t, c, 2, 1)
			must(t, !c.refreshDemand && !c.refreshOnPlacement, "not satisfied during cooldown")
			time.Sleep(time.Until(c.hostedBackoffUntil))
			loop := newCoordinatorLoop(t.Context(), c)
			ret := make(chan error, 1)
			go func() { _, err := loop.HandleDesiredRunnerCount(t.Context(), 2); ret <- err }()
			noErr(t, loop.runOrdinaryCall(<-loop.calls))
			noErr(t, <-ret)
			must(t, w.dispatched == 1, "dispatched without live demand")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			mustDemand(t, c, 1)
			w.assignedJobs, c.refreshDemand = 1, false
			c.hostedBackoffUntil = time.Now().Add(time.Second)
			w.onGetRun = func(_ context.Context, id int64) (*workflowRun, error) {
				time.Sleep(2 * time.Second)
				return w.defaultGetRun(id)
			}
			demandN(t, c, 2, 2)
			must(t, w.dispatched == 1 && w.demandCalls > 0, "cooldown crossing skipped demand refresh")
		})
	})

	t.Run("hosted_retry_crosses_deadline_and_returning_slot_refreshes", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 0)
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			startLoops(t, cancel, []*coordinatorLoop{loop})
			mustInvoke(t, loop, func(context.Context) error {
				loop.demandObserved, loop.desiredCount, w.assignedJobs = true, 1, 1
				c.hostedBackoffUntil = time.Now().Add(cleanupRetryDelay)
				time.Sleep(2 * cleanupRetryDelay)
				return nil
			})
			synctest.Wait()
			must(t, w.dispatched == 1, "expected dispatch after backoff")
		})
		c, w, _ := concurrentFixture(t, 0)
		c.hostedDisabled, c.refreshDemand, w.assignedJobs = true, true, 1
		demandN(t, c, 3, 1)
		must(t, w.demandCalls == 1, "waiting made too many demand reads")
		w.assignedJobs = 0
		c.device.pollNow(0)
		demandN(t, c, 2, 1)
		must(t, len(c.state.Leases) == 0 && w.demandCalls == 3, "returning capacity used stale demand")
	})

	t.Run("hosted_cleanup_retry_capacity_wakes", func(t *testing.T) {
		setup := func(t *testing.T) (*coordinator, *coordinatorLoop) {
			c, w, _ := concurrentFixture(t, 0)
			loop := newCoordinatorLoop(t.Context(), c)
			mustRouter(t, loop)
			loop.demandObserved, loop.desiredCount = true, 1
			noErr(t, loop.redrive())
			<-loop.capacityChanged
			finishRun(w.run, "startup_failure")
			w.deleteErr = &apiError{502}
			noErr(t, loop.redrive())
			time.Sleep(cleanupRetryDelay)
			return c, loop
		}
		synctest.Test(t, func(t *testing.T) {
			c, loop := setup(t)
			c.device.pollNow(0)
			recvWake(t, loop.capacityChanged, "missing capacity wake")
			noErr(t, loop.redrive())
			if c.device.slots[0].offer == nil {
				select {
				case <-loop.capacityChanged:
					noErr(t, loop.redrive())
				default:
				}
			}
			must(t, c.device.slots[0].offer != nil, "capacity wake consumed by failed hosted cleanup")
		})
		synctest.Test(t, func(t *testing.T) {
			c, loop := setup(t)
			drainWake(loop.capacityChanged)
			c.device.forget(c.state.Owner)
			noErr(t, loop.redrive())
			recvWake(t, loop.capacityChanged, "deferred cleanup consumed placement turn")
			noErr(t, loop.redrive())
			c.device.pollNow(0)
			recvWake(t, loop.capacityChanged, "returning capacity did not wake queue")
			noErr(t, loop.redrive())
			must(t, c.device.slots[0].offer != nil, "expected new local offer")
		})
	})
}

func TestFenceSchedulingFairnessAndPriority(t *testing.T) {
	t.Run("stops_when_covered_and_sibling_uses_slot", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		for _, req := range issueSlots(t, c, 2, 2) {
			expireLocal(c, req.Runner, time.Second)
		}
		w.busy, w.assignedJobs = true, 1
		calls := 0
		w.onRunnerBusy = func(context.Context, string, int) (bool, error) { calls++; return w.busy, nil }
		mustDemand(t, c, 1)
		must(t, calls == 1 && len(w.runners) == 2 && w.dispatched == 0, calls, w.dispatched)

		c2, w2, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c2, 0, 1)
		expireLocal(c2, first.Runner, time.Second)
		w2.onRunnerBusy, w2.assignedJobs = busyErr(&apiError{503}), 1
		mustDemand(t, c2, 1)
		must(t, c2.fenceRetryAt[first.Runner].After(time.Now()), "expected pending fence retry")
		w2.assignedJobs = 2
		issueLocal(t, c2, 1, 2)
	})

	t.Run("fence_backoff_yields_slot_and_offer_expires_independently", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		first := issueLocal(t, c, 0, 1)
		expireLocal(c, first.Runner, time.Second)
		w.assignedJobs, w.onRunnerBusy = 1, busyErr(&apiError{503})
		c.device.wait(c.state.Owner)
		c.device.wait("other")
		mustDemand(t, c, 1)
		slot, ok := c.device.claim("other", "sibling")
		must(t, ok && slot == 1, "fence backoff blocked independent queue", slot, ok)

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			first := issueLocal(t, c, 0, 1)
			expireLocal(c, first.Runner, time.Second)
			w.assignedJobs, w.onRunnerBusy = 1, busyErr(&apiError{503})
			c.fenceDelay = map[string]time.Duration{first.Runner: 30 * time.Second}
			loop, router := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			mustInvoke(t, loop, func(context.Context) error { w.assignedJobs = 2; return nil })
			router.queue.pollNow(1)
			mustLoopDemand(t, loop, 2)
			mustOffer(t, router.queue, 1)
			time.Sleep(offerLifetime)
			synctest.Wait()
			must(t, w.dispatched == 1 && c.fenceRetryAt[first.Runner].After(time.Now()), "missed independent offer expiry")
		})
	})

	t.Run("fence_failure_leaves_sibling_removable_and_due_fence_refreshes", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		issueSlots(t, c, 2, 2)
		names := c.names()
		for _, name := range names {
			expireLocal(c, name, time.Second)
		}
		badID := c.state.Leases[names[0]].RunnerID
		w.onRunnerBusy = func(_ context.Context, _ string, id int) (bool, error) {
			if id == badID {
				return false, &apiError{503}
			}
			return w.busy, nil
		}
		w.assignedJobs = 2
		mustDemand(t, c, 2)
		must(t, !c.state.Leases[names[1]].Local.Fenced, "second fence ran same turn")
		mustDemand(t, c, 2)
		must(t, c.fenceRetryAt[names[0]].After(time.Now()) && c.state.Leases[names[1]].Local.Fenced && w.dispatched == 1, "expected deferred + replacement")
		mustDemand(t, c, 2)
		must(t, w.dispatched == 1, "duplicate replacement while first fence uncertain")

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			reqs := issueSlots(t, c, 2, 2)
			expireLocal(c, reqs[0].Runner, time.Second)
			c.state.Leases[reqs[1].Runner].Local.JobStarted = true
			c.scheduleFenceRetry(reqs[0].Runner)
			c.refreshDemand, w.assignedJobs = false, 2
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			loop.desiredCount, loop.demandObserved = 1, true
			startLoops(t, cancel, []*coordinatorLoop{loop})
			time.Sleep(cleanupRetryDelay)
			synctest.Wait()
			must(t, w.dispatched == 1 && c.state.Leases[reqs[0].Runner].Local.Fenced, "stale count suppressed fence retry")
		})
	})

	t.Run("completion_wakes_blocked_offer_and_startup_expiry", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			first, offer := issuedWithSiblingOffer(t, c, 2)
			expireLocal(c, first.Runner, time.Second)
			expireLocal(c, offer.Runner, time.Second)
			w.assignedJobs = 1
			badID := c.state.Leases[first.Runner].RunnerID
			w.onRunnerBusy = func(_ context.Context, _ string, id int) (bool, error) {
				if id == badID {
					return false, &apiError{503}
				}
				return w.busy, nil
			}
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			synctest.Wait()
			must(t, c.fenceBlockedOffer == offer.Runner, "offer did not wait for fence")
			mustInvoke(t, loop, func(ctx context.Context) error {
				return c.HandleJobCompleted(ctx, &scaleset.JobCompleted{RunnerName: first.Runner, RunnerID: badID})
			})
			synctest.Wait()
			must(t, c.fenceRetryAt[first.Runner].IsZero() && w.dispatched == 1, "completion failed to unblock conversion")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 1)
			req := issueLocal(t, c, 0, 1)
			loop, stop := startOfferLoop(t, c)
			defer stop()
			time.Sleep(localStartupLifetime - time.Nanosecond)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error { must(t, w.dispatched == 0, "dispatched early"); return nil })
			time.Sleep(time.Nanosecond)
			synctest.Wait()
			must(t, c.state.Leases[req.Runner].Local.Fenced && w.dispatched == 1, "startup expiry did not fence")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			reqs := issueSlots(t, c, 2, 2)
			mustJobStarted(t, c, reqs[1].Runner, c.state.Leases[reqs[1].Runner].RunnerID, 0)
			c.hostedDisabled, w.assignedJobs = true, 2
			loop, router := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			synctest.Wait()
			router.queue.pollNow(2)
			synctest.Wait()
			must(t, c.state.Leases[reqs[0].Runner].Local.Fenced && router.queue.pollNow(2) != nil, "returning capacity ignored")
		})
	})

	t.Run("fence_continuation_reuses_hosted_status_and_slow_deadline_wakes_sibling", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			const hosted, local = 8, 8
			c, w, _ := multipleFallbackFixture(t, hosted+1)
			demandN(t, c, hosted, hosted)
			for slot := range local {
				c.device.pollNow(slot)
				issueLocal(t, c, slot, hosted+slot+1)
			}
			time.Sleep(localStartupLifetime)
			w.assignedJobs = hosted + 1
			w.onGetRun = func(_ context.Context, id int64) (*workflowRun, error) {
				time.Sleep(time.Second)
				return w.defaultGetRun(id)
			}
			loop := newCoordinatorLoop(t.Context(), c)
			loop.demandObserved, loop.desiredCount = true, hosted+1
			mustRouter(t, loop)
			before := w.getCalls
			for range local + 1 {
				noErr(t, loop.redrive())
				if w.dispatched == hosted+1 {
					must(t, w.getCalls-before == hosted, "extra hosted lookups", w.getCalls-before)
					return
				}
				recvWake(t, loop.capacityChanged, "missing fence continuation wake")
			}
			t.Fatal("missing replacement")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issueSlots(t, c, 2, 2)
			names := c.names()
			for _, name := range names {
				expireLocal(c, name, time.Second)
			}
			w.assignedJobs = 1
			first := c.state.Leases[names[0]].RunnerID
			var calls []int
			w.onRunnerBusy = func(_ context.Context, _ string, id int) (bool, error) {
				calls = append(calls, id)
				if id == first {
					time.Sleep(30 * time.Second)
				}
				return w.busy, nil
			}
			w.onRemoveRunner = func(ctx context.Context, id int64) error {
				if id == int64(first) {
					<-ctx.Done()
					return ctx.Err()
				}
				delete(w.runners, names[1])
				return nil
			}
			loop := newCoordinatorLoop(t.Context(), c)
			mustRouter(t, loop)
			loop.demandObserved, loop.desiredCount = true, 1
			noErr(t, loop.redrive())
			must(t, len(calls) == 1 && calls[0] == first, calls)
			recvWake(t, loop.capacityChanged, "no continuation")
			noErr(t, loop.redrive())
			must(t, c.state.Leases[names[1]].Local.Fenced, "sibling did not fence")
		})
	})

	t.Run("multi_queue_fifo_and_parallel_idle_slot", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, false)
			for i, loop := range loops {
				worlds[i].assignedJobs = 2
				mustLoopDemand(t, loop, 2)
				synctest.Wait()
				must(t, worlds[i].dispatched == 1, "queue did not fill hosted slot", i)
			}
			mustLoopDemand(t, loops[0], 2)
			router.queue.pollNow(0)
			synctest.Wait()
			offer := router.queue.pollNow(0)
			must(t, offer != nil && offer.Owner == loops[0].worker.state.Owner, "first queue lost FIFO turn")
		})
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, false)
			first, second := loops[0], loops[1]
			mustLoopDemand(t, first, 2)
			synctest.Wait()
			entered, release := make(chan struct{}, 1), make(chan struct{})
			defer close(release)
			mustInvoke(t, first, func(context.Context) error {
				worlds[0].assignedJobs = 1
				worlds[0].onGetScaleSet = func(ctx context.Context, id int) (*scaleset.RunnerScaleSet, error) {
					select {
					case entered <- struct{}{}:
					default:
					}
					select {
					case <-release:
						return &scaleset.RunnerScaleSet{ID: id, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: worlds[0].assignedJobs}}, nil
					case <-ctx.Done():
						return nil, ctx.Err()
					}
				}
				return nil
			})
			router.queue.pollNow(0)
			router.queue.pollNow(1)
			synctest.Wait()
			recvWake(t, entered, "expected demand check")
			mustLoopDemand(t, second, 1)
			synctest.Wait()
			for slot := range 2 {
				if offer := router.queue.pollNow(slot); offer != nil && offer.Owner == second.worker.state.Owner {
					return
				}
			}
			t.Fatalf("second queue received no local offer; hosted=%d", worlds[1].dispatched)
		})
	})

	for _, placement := range []bool{false, true} {
		t.Run("renewal_turn_between_fences/"+map[bool]string{false: "queued", true: "placement"}[placement], func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 4)
				if placement {
					c.maxFallbackRunners = 2
				}
				issued := make(map[string]deviceRequest)
				for _, req := range issueSlots(t, c, 4, 4) {
					issued[req.Runner] = req
				}
				names := c.names()
				for _, name := range names[:2] {
					expireLocal(c, name, time.Second)
				}
				w.assignedJobs = 3
				if placement {
					w.assignedJobs = 4
				}
				firstID, secondID := c.state.Leases[names[0]].RunnerID, c.state.Leases[names[1]].RunnerID
				firstEntered, releaseFirst := make(chan struct{}), make(chan struct{})
				w.onRunnerBusy = func(_ context.Context, _ string, id int) (bool, error) {
					if id == firstID {
						close(firstEntered)
						<-releaseFirst
					} else if id == secondID {
						time.Sleep(29 * time.Second)
					}
					return w.busy, nil
				}
				renew := func(loop *coordinatorLoop, req deviceRequest) error {
					ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
					defer cancel()
					return loop.invokeRenewal(ctx, func(ctx context.Context) error {
						auth, err := c.renewDevice(ctx, req)
						if err == nil && !auth.Continue {
							return errors.New("renewal denied")
						}
						return err
					})
				}
				if !placement {
					loop, _ := startLoop(t, c)
					scaled, event := make(chan error, 1), make(chan error, 1)
					go func() { _, err := loop.HandleDesiredRunnerCount(t.Context(), 3); scaled <- err }()
					<-firstEntered
					go func() { _, err := loop.HandleDesiredRunnerCount(t.Context(), 3); event <- err }()
					synctest.Wait()
					renewed := make(chan error, 2)
					for _, name := range names[2:] {
						go func() { renewed <- renew(loop, issued[name]) }()
					}
					synctest.Wait()
					close(releaseFirst)
					noErr(t, <-scaled)
					noErr(t, <-event)
					for range 2 {
						noErr(t, <-renewed)
					}
					return
				}
				loop := newCoordinatorLoop(t.Context(), c)
				mustRouter(t, loop)
				loop.demandObserved, loop.desiredCount = true, 4
				first, renewed := make(chan error, 1), make(chan error, 1)
				go func() { first <- loop.redrive() }()
				<-firstEntered
				go func() { renewed <- renew(loop, issued[names[2]]) }()
				synctest.Wait()
				close(releaseFirst)
				noErr(t, <-first)
				must(t, w.dispatched == 1, "first fence dispatch")
				<-loop.capacityChanged
				noErr(t, loop.redrive())
				must(t, w.dispatched == 2, "second fence dispatch")
				noErr(t, <-renewed)
			})
		})
	}

	t.Run("event_loop_priority_and_budget_invariants", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			const slots = 4
			c, w, _ := concurrentFixture(t, slots)
			reqs := issueSlots(t, c, slots, slots)
			loop := newCoordinatorLoop(t.Context(), c)
			router := mustRouter(t, loop)
			w.assignedJobs = slots + 1
			scaled := make(chan error, 1)
			go func() { _, err := loop.HandleDesiredRunnerCount(t.Context(), slots+1); scaled <- err }()
			call := <-loop.calls
			renewed := make(chan error, slots)
			for _, req := range reqs {
				go func() {
					renewed <- router.invokeCall(t.Context(), req, true, func(ctx context.Context, worker *coordinator) error {
						time.Sleep(15*time.Second + 250*time.Millisecond)
						auth, err := worker.renewDevice(ctx, req)
						if err == nil && !auth.Continue {
							return errors.New("renewal denied")
						}
						return err
					})
				}()
			}
			synctest.Wait()
			noErr(t, loop.runOrdinaryCall(call))
			for range slots {
				noErr(t, <-renewed)
			}
			noErr(t, <-scaled)
			must(t, c.paused == nil && w.dispatched == 1, "expected fresh placement")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 1)
			req := issueLocal(t, c, 0, 1)
			l := c.state.Leases[req.Runner]
			l.Local.Expires, w.busy = time.Now().Add(time.Second), false
			loop, router := startLoop(t, c)
			gate, blocked := make(chan struct{}), make(chan struct{})
			go func() {
				_ = loop.invoke(t.Context(), func(context.Context) error { close(blocked); <-gate; return nil })
			}()
			<-blocked
			started := make(chan error, 1)
			go func() {
				started <- loop.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: l.Name, RunnerID: l.RunnerID})
			}()
			synctest.Wait()
			renewal := make(chan bool, 1)
			go func() {
				var auth *deviceAuthorization
				err := router.invokeCall(t.Context(), req, true, func(ctx context.Context, c *coordinator) error {
					var err error
					auth, err = c.renewDevice(ctx, req)
					return err
				})
				renewal <- err == nil && auth.Continue
			}()
			synctest.Wait()
			time.Sleep(time.Second)
			close(gate)
			must(t, <-renewal, "later renewal overtook queued JobStarted")
			noErr(t, <-started)
		})
		synctest.Test(t, func(t *testing.T) {
			c, _, _ := concurrentFixture(t, 1)
			mustDemand(t, c, 1)
			req := requestFor(mustOffer(t, c.device, 0))
			loop := newCoordinatorLoop(t.Context(), c)
			accepted, finished := make(chan error, 1), make(chan error, 1)
			go func() {
				accepted <- loop.invoke(t.Context(), func(ctx context.Context) error { _, err := c.acceptDevice(ctx, req); return err })
			}()
			call := <-loop.calls
			go func() {
				finished <- loop.invokeRenewal(t.Context(), func(context.Context) error { time.Sleep(2 * offerLifetime); return nil })
			}()
			synctest.Wait()
			noErr(t, loop.runOrdinaryCall(call))
			err := <-accepted
			select {
			case queued := <-loop.renewals:
				_ = loop.runCall(queued)
			default:
			}
			<-finished
			noErr(t, err)
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			reqs := issueSlots(t, c, 2, 2)
			l := c.state.Leases[reqs[0].Runner]
			l.Local.Expires, w.busy, w.assignedJobs = time.Now().Add(-time.Second), false, 2
			loop := newCoordinatorLoop(t.Context(), c)
			loop.demandObserved, loop.desiredCount = true, 2
			events := make(chan error, maximumAssignments+1)
			for range maximumAssignments {
				go func() {
					events <- loop.invokeRenewal(t.Context(), func(ctx context.Context) error { _, err := c.renewDevice(ctx, reqs[1]); return err })
				}()
			}
			synctest.Wait()
			go func() {
				events <- loop.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerID: l.RunnerID, RunnerName: reqs[0].Runner})
			}()
			synctest.Wait()
			noErr(t, loop.redrive())
			select {
			case queued := <-loop.jobEvents:
				_ = loop.runCall(queued)
			default:
			}
			for range maximumAssignments + 1 {
				noErr(t, <-events)
			}
			must(t, !c.state.Leases[reqs[0].Runner].Local.Fenced && w.dispatched == 0, "started runner was replaced")
		})
	})
}

func TestFutureSkewedStartupExpiryWakesOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, store := concurrentFixture(t, 1)
		req := issueLocal(t, c, 0, 1)
		c.hostedDisabled = true
		loop, stop := startOfferLoop(t, c)
		defer stop()
		mustInvoke(t, loop, func(context.Context) error {
			next := *c.state.Leases[req.Runner].Local
			next.Expires = time.Now().Add(localStartupLifetime + 5*time.Second)
			return c.assigned(req.Runner).saveLocal(&next)
		})
		synctest.Wait()
		must(t, w.demandCalls == 1 && slices.Contains(c.device.waiting, c.state.Owner), "expiry wake did not settle", w.demandCalls)
		must(t, mustLoad(t, store, c.state.Config).Leases[req.Runner].Local.Expires.Equal(expiredSentinel), "startup expiry was not persisted")

		// The original timestamp would now be inside the normal startup window again.
		time.Sleep(6 * time.Second)
		synctest.Wait()
		mustInvoke(t, loop, func(context.Context) error {
			must(t, !mustRenew(t, c, req).Continue, "idle runner regained authorization")
			w.busy = true
			must(t, mustRenew(t, c, req).Continue && c.state.Leases[req.Runner].Local.JobStarted, "busy runner was not promoted")
			return nil
		})
	})
}
