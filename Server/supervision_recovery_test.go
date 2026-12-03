package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestSupervisorReloadPreservesHostedDisableCooldownAndPause(t *testing.T) {
	t.Run("hosted-disabled-and-rate-limit", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 0)
			w.dispatchErr = &apiError{422}
			mustDemand(t, c, 1)
			if !c.hostedDisabled || w.dispatched != 1 {
				t.Fatal("expected initial hosted rejection")
			}
			w.dispatchErr = nil
			cooldown := time.Now().Add(30 * time.Minute)
			c.hostedRateLimitUntil = cooldown
			c.device.pollNow(0)
			req := issueLocal(t, c, 0, 1)
			runnerID := c.state.Leases[req.Runner].RunnerID
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			reloaded := reloadWithDemand(p, w, 2)
			router := mustRouter(t, p.loop)
			c.save = func(*state) error { return errors.New("local event write failed") }
			defer superviseQueues(t, ctx, cancel, router, p)()
			synctest.Wait()
			if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: runnerID, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
				t.Fatal("expected journal write error")
			}
			advanceTime(listenerRetryDelay)
			recvWake(t, reloaded, "replacement session did not open")
			if !p.loop.worker.hostedDisabled || !p.loop.worker.hostedRateLimitUntil.Equal(cooldown) || w.dispatched != 1 {
				t.Fatalf("reload cleared hosted disable/cooldown: disabled=%v cooldown=%v dispatched=%d",
					p.loop.worker.hostedDisabled, p.loop.worker.hostedRateLimitUntil, w.dispatched)
			}
		})
	})

	t.Run("permanent-pause-survives-reload", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 1)
			req := issueLocal(t, c, 0, 1)
			permanent := errors.New("operator pause")
			c.paused = permanent
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			reloadWithDemand(p, w, 1)
			router := mustRouter(t, p.loop)
			c.save = func(*state) error { return errors.New("transient journal write failure") }
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			synctest.Wait()
			if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
				t.Fatal("expected journal write error")
			}
			advanceTime(listenerRetryDelay)
			if !errors.Is(p.loop.worker.paused, permanent) {
				t.Fatalf("reload cleared permanent pause: %v", p.loop.worker.paused)
			}
			if err := router.invokeCall(ctx, req, false, func(ctx context.Context, worker *coordinator) error {
				return worker.completeDevice(ctx, req)
			}); err != nil {
				t.Fatal(err)
			}
			router.queue.pollNow(0)
			synctest.Wait()
			if err := <-done; !errors.Is(err, permanent) {
				t.Fatalf("paused queue did not stop with original error after local finished: %v", err)
			}
		})
	})
}

func TestSupervisorPersistsPendingStartupRetraction(t *testing.T) {
	for _, tc := range []struct {
		cause                                   string
		slots, initialDemand, replacementDemand int
	}{
		{"timer", 2, 2, 2},
		{"renewal_before_timer", 1, 0, 0},
		{"surplus", 2, 0, 2},
	} {
		t.Run(tc.cause, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				c, w, store := concurrentFixture(t, tc.slots)
				c.hostedDisabled = true
				reqs := issueSlots(t, c, tc.slots, tc.slots)
				if tc.cause != "surplus" {
					// The clock catches up during supervisor backoff. Reload must retain
					// the expiry that the timer or renewal observed before the write failed.
					for _, req := range reqs {
						next := *c.state.Leases[req.Runner].Local
						next.Expires = time.Now().Add(localStartupLifetime + 4*time.Second)
						noErr(t, c.assigned(req.Runner).saveLocal(&next))
					}
				}
				c.save = func(*state) error { return syscall.ENOSPC }
				p := testPlatform(t, ctx, c, &controlledMessages{initial: tc.initialDemand})
				p.store = store
				reloaded := reloadWithDemand(p, w, tc.replacementDemand)
				router := mustRouter(t, p.loop)
				original := p.loop
				defer superviseQueues(t, ctx, cancel, router, p)()
				synctest.Wait()
				if tc.cause == "renewal_before_timer" {
					req := reqs[0]
					err := router.invokeCall(ctx, req, true, func(ctx context.Context, worker *coordinator) error {
						_, err := worker.renewDevice(ctx, req)
						return err
					})
					must(t, isJournalWrite(err), "renewal did not surface the failed retraction", err)
					synctest.Wait()
				}
				must(t, original.ctx.Err() != nil, "failed retraction did not stop the original worker")
				advanceTime(listenerRetryDelay)
				recvWake(t, reloaded, "replacement session did not open")
				saved, err := store.read()
				noErr(t, err)
				for _, req := range reqs {
					expectRenewal(t, router, req, false)
					l := saved.Leases[req.Runner]
					must(t, l != nil && l.Local.Expires.Equal(expiredSentinel), "observed expiry lost on reload", req.Runner)
				}
				w.busy = true
				expectRenewal(t, router, reqs[0], true)
				saved, err = store.read()
				noErr(t, err)
				must(t, saved.Leases[reqs[0].Runner].Local.JobStarted, "verified running job was not durably promoted")
			})
		})
	}
}

func TestSupervisorReloadDefersVerificationTimerDuringColdDeviceProtection(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 1)
		req := issueLocal(t, c, 0, 1)
		p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
		p.store = store
		allowSession := make(chan struct{})
		openOnReload(p, w, func(ctx context.Context) (listenerSession, error) {
			select {
			case <-allowSession:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
			return &controlledMessages{initial: 1}, nil
		})
		router := mustRouter(t, p.loop)
		defer superviseQueues(t, ctx, cancel, router, p)()
		synctest.Wait()
		if err := p.loop.invoke(ctx, func(context.Context) error {
			c.paused = &temporaryStatusError{errors.New("status unavailable")}
			c.verificationRetryAt = time.Now().Add(time.Second)
			c.verificationRetryDelay = cleanupRetryDelay
			c.save = func(*state) error { return errors.New("trigger reload") }
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
			t.Fatal("expected journal write error")
		}
		time.Sleep(listenerRetryDelay)
		// If the overdue verification timer spins under protectColdDevices, synctest.Wait never settles.
		synctest.Wait()
		if err := p.loop.invoke(ctx, func(context.Context) error {
			if !p.loop.worker.verificationPaused() {
				return errors.New("expected verification pause to be carried while cold devices are protected")
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		close(allowSession)
		synctest.Wait()
		if err := p.loop.invoke(ctx, func(context.Context) error {
			if p.loop.worker.verificationPaused() {
				return errors.New("expected verification pause to clear after first demand callback")
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
	})
}

func TestSupervisorReloadPreservesCleanupRetryCooldown(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 1)
		req := issueLocal(t, c, 0, 1)
		hostedName := "yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef"
		c.state.Leases[hostedName] = &lease{
			Name:          hostedName,
			Created:       time.Now().UTC(),
			CleanupIntent: true,
			Conclusion:    "rate_limited",
		}
		noErr(t, store.save(c.state))
		retryUntil := time.Now().Add(time.Hour)
		c.cleanupRetry = map[string]leaseRetry{
			hostedName: {until: retryUntil, delay: cleanupRetryDelay},
		}
		c.hostedRateLimitUntil = retryUntil
		p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
		p.store = store
		reloaded := reloadWithDemand(p, w, 1)
		router := mustRouter(t, p.loop)
		c.save = func(*state) error { return errors.New("local event write failed") }
		defer superviseQueues(t, ctx, cancel, router, p)()
		synctest.Wait()
		if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
			t.Fatal("expected journal write error")
		}
		advanceTime(listenerRetryDelay)
		recvWake(t, reloaded, "replacement session did not open")
		if err := p.loop.invoke(ctx, func(context.Context) error {
			if p.loop.worker.state.Leases[hostedName] == nil || !p.loop.worker.cleanupRetry[hostedName].until.Equal(retryUntil) {
				return fmt.Errorf("reload dropped cleanupRetry cooldown: lease=%v retry=%+v",
					p.loop.worker.state.Leases[hostedName], p.loop.worker.cleanupRetry[hostedName])
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		advanceTime(time.Hour)
		if err := p.loop.invoke(ctx, func(context.Context) error {
			if p.loop.worker.state.Leases[hostedName] != nil {
				return errors.New("hosted cleanup did not run after carried cooldown elapsed")
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
	})
}

// A failed save before rename leaves the last journal intact. A failed
// directory sync leaves the replacement visible without establishing durability.
func failJournalSave(c *coordinator, store *stateStore, afterRename bool, fail func(*state) bool) {
	c.save = func(s *state) error {
		if !fail(s) {
			return store.save(s)
		}
		if !afterRename {
			return syscall.ENOSPC
		}
		syncDir := store.syncDir
		store.syncDir = func(*os.File) error { return syscall.EIO }
		defer func() { store.syncDir = syncDir }()
		return store.save(s)
	}
}

func TestDueHostedCleanupRetractsKnownLocalSurplus(t *testing.T) {
	for _, tc := range []struct {
		name                              string
		count, wantRenewals               int
		unavailable, refresh, failCleanup bool
	}{
		{name: "zero demand"},
		{name: "one job", count: 1, wantRenewals: 1},
		{name: "unavailable demand", unavailable: true, wantRenewals: 2},
		{name: "positive demand needs refresh", count: 1, refresh: true, wantRenewals: 2},
		{name: "failed hosted deletion", failCleanup: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, w, store := concurrentFixture(t, 2)
			w.assignedJobs = 3
			reqs := issueSlots(t, c, 2, 3)
			mustDemand(t, c, 3)
			hosted := w.runner.Name
			must(t, w.dispatched == 1 && c.state.Leases[hosted].Local == nil, "missing hosted runner")
			noErr(t, c.assigned(hosted).beginCleanup("success"))
			if tc.failCleanup {
				failJournalSave(c, store, false, func(s *state) bool { return s.Leases[hosted] == nil })
			}
			c.demandUnavailable, c.refreshDemand = tc.unavailable, tc.refresh
			w.demandErr = errors.New("statistics unavailable")
			reads := w.demandCalls
			_, err := c.HandleDesiredRunnerCount(t.Context(), tc.count)
			if tc.failCleanup {
				must(t, isJournalWrite(err) && errors.Is(err, syscall.ENOSPC), "expected failed hosted deletion", err)
				p := testPlatform(t, t.Context(), c, &controlledMessages{})
				defer func() { p.cancel() }()
				p.store = store
				reloadWithDemand(p, w, tc.count)
				noErr(t, p.reload(t.Context(), mustRouter(t, p.loop), c))
				c = p.loop.worker
			} else {
				noErr(t, err)
				must(t, c.state.Leases[hosted] == nil, "hosted cleanup did not finish")
			}
			must(t, w.demandCalls == reads, "hosted cleanup waited for a demand read")
			saved, err := store.read()
			noErr(t, err)
			renewed := 0
			for _, req := range reqs {
				allowed := mustRenew(t, c, req).Continue
				must(t, allowed == !saved.Leases[req.Runner].Local.Expires.Equal(expiredSentinel), "renewal disagreed with the journal", req.Slot)
				if allowed {
					renewed++
				}
			}
			mustf(t, renewed == tc.wantRenewals, "%d idle runners renewed, want %d", renewed, tc.wantRenewals)
			if tc.failCleanup {
				w.busy = true
				must(t, mustRenew(t, c, reqs[0]).Continue && c.state.Leases[reqs[0].Runner].Local.JobStarted, "confirmed busy runner did not renew after reload")
			}
		})
	}
}

func TestHostedCleanupStopsAtFirstFailedIntent(t *testing.T) {
	c, world, store := multipleFallbackFixture(t, 3)
	demandN(t, c, 3, 3)
	names := c.names()
	must(t, len(names) == 3, "expected three hosted leases", names)
	first, failed, last := names[0], names[1], names[2]
	for _, run := range world.runs {
		finishRun(run, "success")
	}
	finishRun(world.runs[c.state.Leases[failed].RunID], "failure")
	failJournalSave(c, store, false, func(s *state) bool {
		must(t, c.pendingCleanupIntent == nil, "recorded a recovery intent before the journal write failed")
		l := s.Leases[failed]
		return l != nil && l.CleanupIntent
	})

	_, err := c.HandleDesiredRunnerCount(t.Context(), 0)
	must(t, isJournalWrite(err) && errors.Is(err, syscall.ENOSPC), "lost failed intent write", err)
	saved, err := store.read()
	noErr(t, err)
	failedLease, lastLease := saved.Leases[failed], saved.Leases[last]
	must(t, saved.Leases[first] == nil && failedLease != nil && !failedLease.CleanupIntent && lastLease != nil && !lastLease.CleanupIntent, "continued cleanup after the journal error")

	p := testPlatform(t, t.Context(), c, &controlledMessages{})
	defer func() { p.cancel() }()
	p.store = store
	reloadWithDemand(p, world, 0)
	router := mustRouter(t, p.loop)
	store.syncDir = func(*os.File) error { return syscall.EIO }
	err = p.reload(t.Context(), router, c)
	must(t, isJournalWrite(err) && errors.Is(err, syscall.EIO), "failed reload passed its durability barrier", err)
	store.syncDir = nil
	noErr(t, p.reload(t.Context(), router, c))
	saved, err = store.read()
	noErr(t, err)
	failedLease, lastLease = saved.Leases[failed], saved.Leases[last]
	must(t, failedLease != nil && failedLease.CleanupIntent && failedLease.Conclusion == "failure", "reload lost the failed intent")
	must(t, saved.Leases[first] == nil && lastLease != nil && !lastLease.CleanupIntent, "replayed cleanup for another lease")
}

func TestSupervisorReloadPreservesRejectedDispatch(t *testing.T) {
	for _, tc := range []struct {
		name                               string
		hybrid, finalDeletion, afterRename bool
		status                             int
	}{
		{"hosted_cleanup_intent_before_rename", false, false, false, 422},
		{"hosted_cleanup_intent_after_rename", false, false, true, 422},
		{"hybrid_cleanup_intent_before_rename", true, false, false, 422},
		{"hybrid_final_deletion_after_rename", true, true, true, 422},
		{"hybrid_rate_limited_final_deletion_after_rename", true, true, true, 429},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				c, w, store := newFixture(t)
				if tc.hybrid {
					c.state.Config.DeviceID = testDevice
				}
				var rejection error = &apiError{tc.status}
				if tc.status == 429 {
					rejection = &rateLimitError{apiError: &apiError{429}, retryAt: time.Now().Add(time.Second)}
				}
				// A confirmed dispatch rejection never creates an upstream run.
				w.onDispatch = func(context.Context, *lease, string) (int64, error) {
					if w.runner == nil || w.secret == "" {
						t.Error("dispatch did not acquire the runner and secret")
					}
					w.onDispatch = nil
					w.dispatched++
					return 0, rejection
				}
				failJournalSave(c, store, tc.afterRename, func(s *state) bool {
					l := singleLease(s)
					if tc.finalDeletion {
						return l == nil
					}
					return l != nil && l.CleanupIntent
				})
				p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
				p.store = store
				reloaded := reloadWithDemand(p, w, 1)
				router, err := newDeviceRouter(c.state.Config.DeviceID, []*coordinatorLoop{p.loop})
				noErr(t, err)
				original := p.loop
				run := runSupervisor(ctx, router, p)
				defer func() { cancel(); <-run.done }()
				synctest.Wait()
				must(t, original.ctx.Err() != nil, "failed journal write did not stop the original worker")
				saved, err := store.read()
				noErr(t, err)
				l := singleLease(saved)
				if tc.finalDeletion {
					must(t, l == nil, "final deletion missing from visible journal", l)
				} else {
					must(t, l != nil && l.DispatchIntent && l.RunID == 0 && l.CleanupIntent == tc.afterRename, "unexpected journal after failed cleanup write", l)
					must(t, !tc.afterRename || l.Conclusion == "rejected", "visible cleanup lost the rejection", l)
				}

				advanceTime(listenerRetryDelay)
				saved, err = store.read()
				noErr(t, err)
				must(t, len(saved.Leases) == 0 && w.runner == nil && w.secret == "" && w.dispatched == 1, "recovery leaked resources or dispatched again", saved, w.runner, w.dispatched)
				if !tc.hybrid {
					err = run.stopped(t)
					must(t, err != nil && strings.Contains(err.Error(), "bootstrap dispatch rejected"), "hosted queue lost its terminal rejection", err)
					return
				}
				recvWake(t, reloaded, "hybrid queue failed to reopen its session")
				worker := p.loop.worker
				if tc.status == 429 {
					must(t, worker.hostedBackoffDelay >= time.Minute && worker.hostedBackoffActive(), "lost the rate-limit cooldown", worker.hostedBackoffDelay)
					return
				}
				must(t, worker.hostedDisabled, "permanent rejection did not disable hosted provisioning")
				must(t, router.queue.pollNow(0) == nil, "unexpected offer before polling")
				synctest.Wait()
				offer := mustOffer(t, router.queue, 0)
				resp := requestDevice(router.deviceHandler(testToken), "accept", requestFor(offer))
				must(t, resp.Code == 200 && w.runner != nil && w.runner.Name == offer.Runner && w.dispatched == 1, "hybrid queue could not serve local work", resp.Code, resp.Body)
			})
		})
	}
}

func TestSupervisorReloadPreservesFailedBootstrapOutcome(t *testing.T) {
	for _, tc := range []struct {
		name                string
		hybrid, afterRename bool
	}{
		{"hosted_final_deletion_after_rename", false, true},
		{"hybrid_final_deletion_after_rename", true, true},
		{"hybrid_final_deletion_before_rename", true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				c, w, store := newFixture(t)
				if tc.hybrid {
					c.state.Config.DeviceID = testDevice
				}
				mustDemand(t, c, 1)
				finishRun(w.run, "failure")
				noErr(t, c.assigned(singleLease(c.state).Name).beginCleanup("failure"))
				var syncs atomic.Int64
				store.syncDir = func(dir *os.File) error { syncs.Add(1); return dir.Sync() }
				failJournalSave(c, store, tc.afterRename, func(s *state) bool { return len(s.Leases) == 0 })
				demand := 1
				if tc.hybrid {
					demand = 0
				}
				p := testPlatform(t, ctx, c, &controlledMessages{initial: demand})
				p.store = store
				reloaded := reloadWithDemand(p, w, demand)
				router, err := newDeviceRouter(c.state.Config.DeviceID, []*coordinatorLoop{p.loop})
				noErr(t, err)
				original := p.loop
				run := runSupervisor(ctx, router, p)
				defer func() { cancel(); <-run.done }()
				synctest.Wait()
				must(t, original.ctx.Err() != nil, "failed final deletion did not stop the original worker")
				saved, err := store.read()
				noErr(t, err)
				must(t, (singleLease(saved) == nil) == tc.afterRename, "unexpected journal after failed deletion", saved)
				before := syncs.Load()
				advanceTime(listenerRetryDelay)
				saved, err = store.read()
				noErr(t, err)
				must(t, syncs.Load() > before && len(saved.Leases) == 0 && w.dispatched == 1, "failure outcome lost or durably deleted lease redispatched", syncs.Load(), saved, w.dispatched)
				if !tc.hybrid {
					err := run.stopped(t)
					must(t, err != nil && strings.Contains(err.Error(), "concluded failure"), "hosted-only queue lost terminal failure", err)
					return
				}
				recvWake(t, reloaded, "hybrid queue failed to reopen its session")
				worker := p.loop.worker
				must(t, worker.hostedBackoffDelay == cleanupRetryDelay && worker.hostedBackoffActive() && !worker.lastHostedFailure.IsZero(), "failure backoff was lost or applied twice", worker.hostedBackoffDelay)
			})
		})
	}
}

func TestSupervisorRechecksStaleLocalAfterFenceWriteFails(t *testing.T) {
	for _, outcome := range []string{"still absent", "registered again"} {
		t.Run(outcome, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				c, w, store := concurrentFixture(t, 1)
				req := issueLocal(t, c, 0, 1)
				runner := w.runners[req.Runner]
				mustJobStarted(t, c, req.Runner, runner.ID, 42)
				delete(w.runners, req.Runner)
				time.Sleep(localContactGrace)

				var probes atomic.Int64
				w.onGetRunner = func(_ context.Context, name string) (*scaleset.RunnerReference, error) {
					if name == req.Runner {
						probes.Add(1)
					}
					return w.runners[name], nil
				}
				failJournalSave(c, store, false, func(s *state) bool { return s.Leases[req.Runner].Local.Fenced })
				p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
				p.store = store
				reappeared := outcome == "registered again"
				reloaded := openOnReload(p, w, func(context.Context) (listenerSession, error) {
					if reappeared {
						w.runners[req.Runner], w.busy = runner, true
					}
					return &controlledMessages{initial: 1}, nil
				})
				router := mustRouter(t, p.loop)
				original := p.loop
				defer superviseQueues(t, ctx, cancel, router, p)()
				synctest.Wait()
				must(t, original.ctx.Err() != nil && probes.Load() == 1, "failed fence did not suspend the first worker", probes.Load())
				must(t, !mustLoad(t, store, c.state.Config).Leases[req.Runner].Local.Fenced, "failed fence reached the journal")

				advanceTime(listenerRetryDelay)
				recvWake(t, reloaded, "replacement session did not open")
				must(t, probes.Load() == 2, "first placement after reload did not recheck the stale runner", probes.Load())
				saved := mustLoad(t, store, c.state.Config)
				if reappeared {
					must(t, !saved.Leases[req.Runner].Local.Fenced && w.dispatched == 0, "registered runner was replaced")
					expectRenewal(t, router, req, true)
				} else {
					must(t, saved.Leases[req.Runner].Local.Fenced && w.dispatched == 1, "absent runner still counted as supply")
				}
			})
		})
	}
}

func TestLocalProbeGraceAcrossReload(t *testing.T) {
	for _, restart := range []string{"same registration", "new registration", "cold start"} {
		t.Run(restart, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store := concurrentFixture(t, 1)
				req := issueLocal(t, c, 0, 1)
				mustJobStarted(t, c, req.Runner, w.runners[req.Runner].ID, 42)
				time.Sleep(time.Minute)
				must(t, mustRenew(t, c, req).Continue, "live runner could not renew")
				time.Sleep(time.Minute)

				saved := mustLoad(t, store, c.state.Config)
				next := &coordinator{state: saved, runners: w, logger: c.logger}
				if restart == "new registration" {
					saved.Leases[req.Runner].RunnerID++
					w.runners[req.Runner].ID = saved.Leases[req.Runner].RunnerID
				}
				if restart != "cold start" {
					next.carryRuntimeLimits(c)
				}
				probes := 0
				w.onGetRunner = func(_ context.Context, name string) (*scaleset.RunnerReference, error) {
					probes++
					return w.runners[name], nil
				}
				probe := func() {
					t.Helper()
					fenced, err := next.probeStaleLocal(t.Context())
					noErr(t, err)
					must(t, !fenced, "registered runner was fenced")
				}
				probe()
				delay := localContactGrace
				if restart == "same registration" {
					delay -= time.Minute // Elapsed since the last renewal.
				}
				time.Sleep(delay - time.Nanosecond)
				probe()
				must(t, probes == 0, "runner was probed before its grace period elapsed")
				time.Sleep(time.Nanosecond)
				probe()
				must(t, probes == 1, "runner was not probed when its grace period elapsed")
			})
		})
	}
}

func TestStaleLocalProbeTimeoutDoesNotStarveSiblingRenewal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		c.hostedDisabled = true
		reqs := issueSlots(t, c, 2, 2)
		for i, req := range reqs {
			mustJobStarted(t, c, req.Runner, i+1, int64(10+i))
		}
		c.localProbeAfter[reqs[0].Runner] = time.Now().Add(-time.Second)
		probeStarted := make(chan struct{}, 1)
		w.onGetRunner = func(ctx context.Context, _ string) (*scaleset.RunnerReference, error) {
			select {
			case probeStarted <- struct{}{}:
			default:
			}
			<-ctx.Done()
			return nil, ctx.Err()
		}
		w.busy = true
		loop, router := startLoop(t, c)
		placement := make(chan error, 1)
		go func() {
			_, err := loop.HandleDesiredRunnerCount(t.Context(), 2)
			placement <- err
		}()
		<-probeStarted
		start := time.Now()
		expectRenewal(t, router, reqs[1], true)
		mustf(t, time.Since(start) < 30*time.Second, "stalled probe delayed sibling renewal by %s", time.Since(start))
		noErr(t, <-placement)
	})
}

func TestStartupExpiryBatchesSimultaneousLeasesIntoOneSave(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, _, store := concurrentFixture(t, 2)
		c.hostedDisabled = true
		reqs := issueSlots(t, c, 2, 2)
		for _, req := range reqs {
			next := *c.state.Leases[req.Runner].Local
			next.Expires = time.Now().Add(-time.Second)
			noErr(t, c.assigned(req.Runner).saveLocal(&next))
		}
		var saves atomic.Int64
		c.save = func(next *state) error {
			saves.Add(1)
			return store.save(next)
		}
		loop, _ := startLoop(t, c)
		mustLoopDemand(t, loop, 2)
		synctest.Wait()
		saved, err := store.read()
		noErr(t, err)
		for _, req := range reqs {
			must(t, saved.Leases[req.Runner].Local.Expires.Equal(expiredSentinel), "missing retraction", req.Runner)
		}
		mustf(t, saves.Load() == 1, "two simultaneous expiries took %d journal saves", saves.Load())
	})
}
