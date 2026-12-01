package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestConcurrentLocalAssignmentsAndCapacityBounds(t *testing.T) {
	t.Run("survive_restart_and_complete_independently", func(t *testing.T) {
		c, w, store := concurrentFixture(t, 3)
		reqs := issueSlots(t, c, 3, 3)
		must(t, len(w.runners) == 3 && w.dispatched == 0, "local jobs serialized or sent to fallback")
		first := c.state.Leases[reqs[0].Runner]
		mustJobCompleted(t, c, first.Name, first.RunnerID, 0, "")
		must(t, c.state.Leases[first.Name].Local.JobCompleted && !c.state.Leases[reqs[1].Runner].Local.JobStarted, "job events crossed")
		saved := mustLoad(t, store, c.state.Config)
		c.state, c.device = saved, newDeviceQueue(nil)
		noErr(t, c.device.restore(saved))
		for i := range reqs {
			c.device.pollNow(i)
			_, ok := c.device.claim("other", "unrelated")
			must(t, !ok, "restart released issued slot")
		}
		wrong := reqs[1]
		wrong.Slot = 0
		_, err := c.acceptDevice(t.Context(), wrong)
		must(t, err != nil && !mustRenew(t, c, wrong).Continue && c.completeDevice(t.Context(), wrong) != nil, "wrong slot acted")
		mustComplete(t, c, reqs[1])
		must(t, len(c.state.Leases) == 2 && len(w.runners) == 2, "cleanup removed siblings")
		mustComplete(t, c, reqs[1])
		w.assignedJobs = 1
		c.device.pollNow(1)
		must(t, mustDemand(t, c, 3) == 2, "cached demand created extra work")
		w.assignedJobs = 2
		must(t, mustDemand(t, c, 3) == 3 && mustOffer(t, c.device, 1).Runner != reqs[1].Runner, "did not refill with new identity")
		for _, req := range []deviceRequest{reqs[0], reqs[2]} {
			must(t, c.state.Leases[req.Runner].Local.Phase == localIssued, "sibling state changed")
		}
	})

	t.Run("cleanup_refills_without_listener_tick", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			loop, router := startLoop(t, c)
			router.queue.pollNow(0)
			router.queue.pollNow(1)
			must(t, mustLoopDemand(t, loop, 2) == 1, "expected 1")
			var first deviceRequest
			for slot := range 2 {
				synctest.Wait()
				req := requestFor(mustOffer(t, router.queue, slot))
				if slot == 0 {
					first = req
				}
				noErr(t, router.invokeCall(t.Context(), req, false, func(ctx context.Context, c *coordinator) error { _, err := c.acceptDevice(ctx, req); return err }))
			}
			synctest.Wait()
			noErr(t, router.invokeCall(t.Context(), first, false, func(ctx context.Context, c *coordinator) error {
				w.assignedJobs = 2
				return c.completeDevice(ctx, first)
			}))
			router.queue.pollNow(0)
			synctest.Wait()
			must(t, mustOffer(t, router.queue, 0).Runner != first.Runner, "new capacity did not refill")
		})
	})

	t.Run("capacity_bounds_and_expired_offer_fallback", func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 3)
		issueSlots(t, c, 3, 20)
		for range 4 {
			must(t, mustDemand(t, c, 20) == 4 && w.dispatched == 1, w.dispatched)
		}

		c2, w2, _ := concurrentFixture(t, 0)
		mustDemand(t, c2, 2)
		c2.device.pollNow(0)
		must(t, mustDemand(t, c2, 2) == 2, "expected 2")
		for _, l := range c2.state.Leases {
			if l.Local != nil {
				l.Local.Expires = time.Now().Add(-time.Second)
			}
		}
		mustDemand(t, c2, 2)
		must(t, len(c2.state.Leases) == 1 && w2.dispatched == 1, "expired offer duplicated fallback")

		c3, _, _ := concurrentFixture(t, maximumAssignments)
		c3.state.Config.LocalOnly, c3.state.Config.Fallback = true, ""
		issueSlots(t, c3, maximumAssignments, 100)
		must(t, mustDemand(t, c3, 100) == maximumAssignments, "exceeded max")
	})
}

func TestConcurrentPublicationPauseAndDecline(t *testing.T) {
	t.Run("publication_and_provisioning_failure_isolation", func(t *testing.T) {
		c, _, store := concurrentFixture(t, 2)
		req := issueLocal(t, c, 0, 1)
		failure := errors.New("journal unavailable")
		c.save = func(*state) error { return failure }
		_, err := c.HandleDesiredRunnerCount(t.Context(), 2)
		must(t, errors.Is(err, failure), err)
		saved := mustLoad(t, store, c.state.Config)
		_, ok := c.device.claim("other", "unrelated")
		must(t, len(saved.Leases) == 1 && saved.Leases[req.Runner].Local.Phase == localIssued && c.device.pollNow(1) == nil && !ok, "failed publication leaked or damaged sibling")

		c2, w2, store2 := concurrentFixture(t, 2)
		reqs := issueSlots(t, c2, 2, 2)
		w2.generateErr = context.DeadlineExceeded
		c2.device.wait(c2.state.Owner)
		must(t, mustDemand(t, c2, 3) == 3 && c2.paused != nil && len(c2.device.waiting) == 0, "hosted failure broke siblings")
		w2.generateErr, w2.busy = nil, true
		for _, r := range reqs {
			must(t, mustRenew(t, c2, r).Continue, "healthy sibling cannot renew")
		}
		must(t, mustDemand(t, c2, 10) == 2 && w2.dispatched == 0 && len(w2.runners) == 2, "paused queue provisioned")
		w2.busy = false
		for _, r := range reqs {
			mustComplete(t, c2, r)
		}
		_, err = c2.HandleDesiredRunnerCount(t.Context(), 10)
		must(t, errors.Is(err, context.DeadlineExceeded) && len(mustLoad(t, store2, c2.state.Config).Leases) == 0, err)

		c3, w3, store3 := concurrentFixture(t, 1)
		issued := issueLocal(t, c3, 0, 1)
		fallback := &lease{Name: "yieldd-bootstrap-00000000-0000-4000-8000-000000000000", Created: time.Now().UTC(), RunnerID: 99, DispatchIntent: true, RunID: 99}
		offer := &lease{Name: "yieldd-bootstrap-ffffffff-ffff-4fff-8fff-ffffffffffff", Created: time.Now().UTC(), Local: &localLease{DeviceID: testDevice, Slot: 1, Phase: localOffered, Expires: time.Now().Add(-time.Second)}}
		c3.state.Leases[fallback.Name], c3.state.Leases[offer.Name] = fallback, offer
		c3.device = newDeviceQueue(nil)
		noErr(t, c3.device.restore(c3.state))
		w3.getErr = errors.New("GitHub unavailable")
		must(t, mustDemand(t, c3, 3) == 2 && c3.paused != nil, "expired offer starved")
		saved3 := mustLoad(t, store3, c3.state.Config)
		must(t, saved3.Leases[offer.Name] == nil && saved3.Leases[issued.Runner] != nil && c3.device.slots[1].owner == "", "cleanup damaged sibling")
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c3)
			loop.demandObserved, loop.desiredCount = true, 3
			startLoops(t, cancel, []*coordinatorLoop{loop})
			before := w3.getCalls
			time.Sleep(time.Minute)
			must(t, w3.getCalls == before, "paused queue spun")
		})

		c4, w4, _ := concurrentFixture(t, 1)
		mustDemand(t, c4, 1)
		req4 := requestFor(mustOffer(t, c4.device, 0))
		c4.paused = errors.New("another assignment failed")
		cred, err := c4.acceptDevice(t.Context(), req4)
		assertDevErr(t, err, 410)
		must(t, cred == nil && len(w4.runners) == 0 && len(w4.events) == 0, "paused queue issued")
		mustComplete(t, c4, req4)
	})

	for _, localOnly := range []bool{false, true} {
		t.Run(fmt.Sprintf("decline_immediate/local_only=%t", localOnly), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 0)
				c.state.Config.LocalOnly = localOnly
				if localOnly {
					c.state.Config.Fallback = ""
				}
				loop, router := startLoop(t, c)
				router.queue.pollNow(0)
				mustLoopDemand(t, loop, 1)
				req := requestFor(mustOffer(t, router.queue, 0))
				before := time.Now()
				handler := router.deviceHandler(testToken)
				must(t, requestDevice(handler, "decline", req).Code == 200, "decline failed")
				synctest.Wait()
				must(t, time.Since(before) == 0 && router.queue.slots[0].owner == "", "decline waited or kept slot")
				must(t, (localOnly && len(c.state.Leases) == 0 && w.dispatched == 0) || (!localOnly && len(c.state.Leases) == 1 && w.dispatched == 1), w.dispatched)
				must(t, requestDevice(handler, "decline", req).Code == 200 && requestDevice(handler, "accept", req).Code == 410, "idempotency/rejection failed")
			})
		})
	}

	t.Run("decline_guards_and_rollback", func(t *testing.T) {
		c, w, store := concurrentFixture(t, 2)
		issued, offer := issuedWithSiblingOffer(t, c, 2)
		offered := requestFor(offer)
		wrong := offered
		wrong.Slot = 0
		for _, req := range []deviceRequest{issued, wrong} {
			assertDevErr(t, c.declineDevice(req), 409)
		}
		failure := errors.New("journal unavailable")
		c.save = func(*state) error { return failure }
		must(t, errors.Is(c.declineDevice(offered), failure), "expected save failure")
		must(t, !mustLoad(t, store, c.state.Config).Leases[offered.Runner].Local.expired() && !c.state.Leases[offered.Runner].Local.expired(), "failed decline mutated offer")
		c.save = store.save
		noErr(t, c.declineDevice(offered))
		c.state = mustLoad(t, store, c.state.Config)
		c.state.Leases[offered.Runner].Local.Expires = time.Now().Add(offerLifetime)
		_, err := c.acceptDevice(t.Context(), offered)
		must(t, err != nil && len(w.events) == 1, "declined offer reopened")
		noErr(t, c.declineDevice(offered))
	})
}

func TestSlowFallbackLongPollsAndJournalValidation(t *testing.T) {
	t.Run("slow_fallback_does_not_block_other_repo", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, false)
			first := loops[0]
			mustLoopDemand(t, first, 2)
			entered, resume := make(chan struct{}, 1), make(chan struct{})
			mustInvoke(t, first, func(context.Context) error {
				worlds[0].onGetRun = func(ctx context.Context, id int64) (*workflowRun, error) {
					select {
					case entered <- struct{}{}:
					default:
					}
					select {
					case <-resume:
						return worlds[0].defaultGetRun(id)
					case <-ctx.Done():
						return nil, ctx.Err()
					}
				}
				return nil
			})
			done := make(chan error, 1)
			go func() { _, err := first.HandleDesiredRunnerCount(t.Context(), 2); done <- err }()
			defer func() { close(resume); noErr(t, <-done) }()
			<-entered
			router.queue.pollNow(0)
			mustLoopDemand(t, loops[1], 1)
			offer := router.queue.pollNow(0)
			must(t, offer != nil && offer.Owner == loops[1].worker.state.Owner && worlds[1].dispatched == 0, "slow fallback blocked Mac slot")
		})
	})

	t.Run("independent_long_polls_and_listener_multi_local", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, _, _ := concurrentFixture(t, 0)
			c.state.Config.LocalOnly, c.state.Config.Fallback = true, ""
			loop, router := startLoop(t, c)
			handler := router.deviceHandler(testToken)
			results := make(chan *httptest.ResponseRecorder, 2)
			for slot := range 2 {
				go func() { results <- requestDevice(handler, "poll", deviceRequest{DeviceID: testDevice, Slot: slot}) }()
			}
			synctest.Wait()
			must(t, requestDevice(handler, "poll", deviceRequest{DeviceID: testDevice, Slot: 1}).Code == 409, "duplicate slot poll")
			for _, slot := range []int{-1, maximumAssignments} {
				must(t, requestDevice(handler, "poll", deviceRequest{DeviceID: testDevice, Slot: slot}).Code == 400, "invalid slot")
			}
			must(t, mustLoopDemand(t, loop, 2) == 1, "expected 1")
			seen := make(map[int]string)
			for range 2 {
				out := <-results
				var offer deviceOffer
				must(t, out.Code == 200 && json.Unmarshal(out.Body.Bytes(), &offer) == nil && seen[offer.Slot] == "", out.Code, offer)
				seen[offer.Slot] = offer.Runner
				must(t, requestDevice(handler, "accept", requestFor(&offer)).Code == 200, "accept failed")
			}
			must(t, seen[0] != seen[1], "two slots received one assignment")
		})
		synctest.Test(t, func(t *testing.T) {
			c, world, _ := concurrentFixture(t, 3)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 3})
			router := mustRouter(t, p.loop)
			for slot := range 3 {
				router.queue.pollNow(slot)
			}
			world.beforeGenerate = func() { time.Sleep(4 * time.Second) }
			done := make(chan error, 1)
			go func() { done <- p.run(ctx, false) }()
			for slot := range 3 {
				synctest.Wait()
				req := requestFor(mustOffer(t, router.queue, slot))
				noErr(t, router.invokeCall(t.Context(), req, false, func(ctx context.Context, c *coordinator) error { _, err := c.acceptDevice(ctx, req); return err }))
			}
			synctest.Wait()
			must(t, len(c.state.Leases) == 3, "listener serialized demand", len(c.state.Leases))
			cancel()
			noErr(t, <-done)
		})
	})

	for _, kind := range []string{"key", "slot", "old"} {
		t.Run("journal_validation/"+kind, func(t *testing.T) {
			c, _, store := concurrentFixture(t, 2)
			issueSlots(t, c, 2, 2)
			names := c.names()
			if kind == "key" {
				c.state.Leases[names[0]] = c.state.Leases[names[1]]
			} else if kind == "slot" {
				c.state.Leases[names[0]].Local.Slot = c.state.Leases[names[1]].Local.Slot
			}
			noErr(t, store.save(c.state))
			if kind == "old" {
				data, _ := store.root.ReadFile("state.json")
				noErr(t, store.root.WriteFile("state.json", []byte(strings.Replace(string(data), `"leases":`, `"lease":`, 1)), 0o600))
			}
			_, err := store.load(c.state.Config)
			must(t, err != nil && (kind != "old" || errors.Is(err, previousVersionState)), err)
		})
	}

	t.Run("oversized_journal_atomic", func(t *testing.T) {
		c, _, store := concurrentFixture(t, 1)
		mustDemand(t, c, 1)
		before, _ := store.root.ReadFile("state.json")
		c.state.Leases[c.names()[0]].Conclusion = strings.Repeat("x", maximumStateBytes)
		must(t, store.save(c.state) != nil, "oversized journal published")
		after, err := store.root.ReadFile("state.json")
		must(t, err == nil && string(before) == string(after), "previous journal replaced")
		mustLoad(t, store, c.state.Config)
		entries, err := fs.ReadDir(store.root.FS(), ".")
		noErr(t, err)
		for _, entry := range entries {
			must(t, !strings.HasSuffix(entry.Name(), ".tmp"), "temp journal leaked")
		}
	})
}

func TestPositiveScaleDown(t *testing.T) {
	for _, localOnly := range []bool{false, true} {
		for _, phase := range []localPhase{localOffered, localAccepted, localDeclined} {
			t.Run(fmt.Sprintf("retires_unused/local_only=%t/%s", localOnly, phase), func(t *testing.T) {
				c, w, store := concurrentFixture(t, 3)
				c.state.Config.LocalOnly = localOnly
				reqs := issueSlots(t, c, 2, 3)
				mustDemand(t, c, 3)
				offer := requestFor(mustOffer(t, c.device, 2))
				a := c.assigned(offer.Runner)
				local := *a.lease.Local
				local.Phase, local.Expires = phase, time.Now().Add(-time.Second)
				noErr(t, a.saveLocal(&local))
				if phase == localAccepted {
					_, err := a.generateRegistration(t.Context())
					noErr(t, err)
				}
				started, idle := reqs[0], reqs[1]
				if started.Runner < idle.Runner {
					started, idle = idle, started
				}
				mustJobStarted(t, c, started.Runner, c.state.Leases[started.Runner].RunnerID, 0)
				must(t, mustDemand(t, c, 1) == 2 && w.dispatched == 0 && c.state.Leases[offer.Runner] == nil && w.runners[offer.Runner] == nil && c.device.slots[2].owner == "", "surplus offer mishandled")
				c.state = mustLoad(t, store, c.state.Config)
				for range 2 {
					mustDemand(t, c, 1)
					must(t, c.state.Leases[idle.Runner].Local.expired() && !c.state.Leases[started.Runner].CleanupIntent && !c.state.Leases[started.Runner].Local.expired(), "scale-down broke started/idle")
				}
				w.busy = true
				must(t, mustRenew(t, c, started).Continue, "started runner lost auth")
				w.busy = false
				must(t, !mustRenew(t, c, idle).Continue && len(w.runners) == 2 && c.device.slots[idle.Slot].owner == c.state.Owner, "surplus idle still authorized")
				mustComplete(t, c, idle)
				must(t, len(c.state.Leases) == 1 && c.state.Leases[started.Runner] != nil && c.device.slots[idle.Slot].owner == "", "cleanup affected started runner")
			})
		}
	}

	for _, desired := range []int{0, 1, 2} {
		t.Run(fmt.Sprintf("idempotent_retry/%d", desired), func(t *testing.T) {
			c, w, store := concurrentFixture(t, 3)
			issueSlots(t, c, 3, 3)
			for range 3 {
				must(t, mustDemand(t, c, desired) == 3, "expected 3")
				c.state = mustLoad(t, store, c.state.Config)
				authorized := 0
				for _, l := range c.state.Leases {
					if mustRenew(t, c, deviceRequest{DeviceID: testDevice, Owner: c.state.Owner, Runner: l.Name, Slot: l.Local.Slot}).Continue {
						authorized++
					}
				}
				mustf(t, authorized == desired && len(w.runners) == 3 && w.dispatched == 0, "authorized=%d want=%d", authorized, desired)
			}
		})
	}

	t.Run("barriers_priorities_and_late_start_renewal", func(t *testing.T) {
		c, w, store := concurrentFixture(t, 2)
		reqs := issueSlots(t, c, 2, 2)
		failure := errors.New("journal unavailable")
		c.save = func(*state) error { return failure }
		_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, failure) && isJournalWrite(err), err)
		saved := mustLoad(t, store, c.state.Config)
		for _, req := range reqs {
			must(t, !saved.Leases[req.Runner].Local.expired() && !c.state.Leases[req.Runner].Local.expired() && c.device.slots[req.Slot].owner == c.state.Owner, "failed save changed auth")
		}
		must(t, len(w.runners) == 2 && w.dispatched == 0, "failed save changed resources")

		c2, w2, store2 := concurrentFixture(t, 0)
		mustDemand(t, c2, 1)
		fallback := singleLease(c2.state).Name
		c2.device.pollNow(0)
		mustDemand(t, c2, 2)
		offer := requestFor(mustOffer(t, c2.device, 0))
		expireLocal(c2, offer.Runner, time.Second)
		must(t, mustDemand(t, c2, 1) == 1, "expected 1")
		saved2 := mustLoad(t, store2, c2.state.Config)
		must(t, saved2.Leases[fallback] != nil && !saved2.Leases[fallback].CleanupIntent && saved2.Leases[offer.Runner] == nil && w2.dispatched == 1 && c2.device.slots[0].owner == "" && !slices.Contains(w2.events, "cancel"), "mishandled fallback or offer")

		c3, w3, _ := concurrentFixture(t, 3)
		reqs3 := issueSlots(t, c3, 2, 3)
		mustDemand(t, c3, 3)
		offer3 := requestFor(mustOffer(t, c3.device, 2))
		must(t, mustDemand(t, c3, 2) == 2 && c3.state.Leases[offer3.Runner] == nil, "live surplus offer kept")
		for _, req := range reqs3 {
			must(t, mustRenew(t, c3, req).Continue, "needed idle retired")
		}
		noErr(t, c3.assigned(reqs3[0].Runner).beginCleanup(""))
		w3.lookupErr = &apiError{503}
		for range 2 {
			must(t, mustDemand(t, c3, 1) == 2 && mustRenew(t, c3, reqs3[1]).Continue, "pending cleanup retired idle worker")
		}

		c4, w4, store4 := concurrentFixture(t, 1)
		req4 := issueLocal(t, c4, 0, 1)
		mustJobStarted(t, c4, req4.Runner, c4.state.Leases[req4.Runner].RunnerID, 0)
		w4.secretErr = errors.New("secret upload interrupted")
		must(t, mustDemand(t, c4, 2) == 2 && c4.paused != nil, "expected pause")
		c4.state, c4.paused, w4.secretErr = mustLoad(t, store4, c4.state.Config), nil, nil
		must(t, mustDemand(t, c4, 1) == 1 && w4.dispatched == 0 && len(w4.runners) == 1 && w4.runners[req4.Runner] != nil && !c4.state.Leases[req4.Runner].CleanupIntent, "restart did not retire surplus fallback")

		c5, w5, _ := concurrentFixture(t, 2)
		issueSlots(t, c5, 2, 2)
		mustDemand(t, c5, 1)
		var retired *lease
		for _, l := range c5.state.Leases {
			if l.Local.expired() {
				retired = l
			}
		}
		must(t, retired != nil, "no surplus retired")
		w5.busy = true
		req5 := deviceRequest{DeviceID: testDevice, Owner: c5.state.Owner, Runner: retired.Name, Slot: retired.Local.Slot}
		must(t, mustRenew(t, c5, req5).Continue && c5.state.Leases[retired.Name].Local.JobStarted && len(c5.state.Leases) == 2 && len(w5.runners) == 2, "revoked confirmed running job")
	})
}
