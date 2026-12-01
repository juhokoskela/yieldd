package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestCoordinatorCoreLifecycleAndSafety(t *testing.T) {
	t.Run("persists_before_side_effects_and_bounds_capacity", func(t *testing.T) {
		c, w, store := newFixture(t)
		must(t, mustDemand(t, c, 0) == 0 && len(w.events) == 0, "idle provisioned")
		checkJournalOmitsCredential(t, c, store)
		w.beforeGenerate = func() {
			s := mustLoad(t, store, testConfig)
			must(t, singleLease(s) != nil && singleLease(s).RunnerID == 0, "registration intent not durable")
		}
		w.beforeDispatch = func() {
			s := mustLoad(t, store, testConfig)
			must(t, singleLease(s).DispatchIntent && singleLease(s).RunnerID == 7, "dispatch intent not durable")
		}
		must(t, mustDemand(t, c, 20) == 1 && reflect.DeepEqual(w.events, []string{"register", "secret", "dispatch"}) && w.secret == "private-jit", w.events)
		demandN(t, c, 3, 20)
		must(t, w.dispatched == 1 && singleLease(mustLoad(t, store, testConfig)).RunID == 99 && w.findCalls == 0 && w.getCalls == 3, w.dispatched, w.findCalls, w.getCalls)
	})

	t.Run("lost_and_unknown_dispatch_reconcile_safely", func(t *testing.T) {
		c, w, store := newFixture(t)
		w.dispatchErr = errors.New("response lost")
		_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil, "expected uncertain dispatch")
		c.state = mustLoad(t, store, testConfig)
		mustDemand(t, c, 1)
		must(t, singleLease(c.state).RunID == 99 && w.dispatched == 1 && w.findCalls == 1, w.dispatched, w.findCalls)

		c2, w2, store2 := newFixture(t)
		w2.dispatchErr = errors.New("lost")
		_, err = c2.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil, "expected uncertain dispatch")
		w2.run = nil
		for range 2 {
			_, err = c2.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, err != nil, "unknown dispatch should stop")
		}
		saved := mustLoad(t, store2, testConfig)
		must(t, w2.dispatched == 1 && singleLease(saved) != nil && singleLease(saved).DispatchIntent, "redispatched or lost obligation")
	})

	for _, phase := range []string{"before-registration", "lost-registration", "lost-secret-upload"} {
		t.Run("interrupted_registration/"+phase, func(t *testing.T) {
			c, w, store := newFixture(t)
			checkJournalOmitsCredential(t, c, store)
			if phase == "lost-secret-upload" {
				w.secretErr = errors.New("upload response lost")
			} else {
				w.generateErr = errors.New("registration interrupted")
			}
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, err != nil, "expected interruption")
			saved := mustLoad(t, store, testConfig)
			l := singleLease(saved)
			must(t, l != nil && !l.DispatchIntent && l.RunnerID == 0, "lost pre-dispatch journal")
			if phase == "lost-registration" {
				w.runner = &scaleset.RunnerReference{ID: 7, Name: l.Name, RunnerScaleSetID: 3}
			} else if phase == "lost-secret-upload" {
				w.secret = "private-jit"
			}
			c.state, w.generateErr, w.secretErr = saved, nil, nil
			before := len(w.events)
			must(t, mustDemand(t, c, 1) == 0 && w.runner == nil && w.secret == "" && w.dispatched == 0 && !slices.Contains(w.events[before:], "register"), "restart cleanup failed")
			w.assignedJobs = 0
			must(t, mustDemand(t, c, 1) == 0 && w.demandCalls == 1, "cached demand replayed")
			w.assignedJobs = 1
			must(t, mustDemand(t, c, 1) == 1 && singleLease(c.state).Name != l.Name && w.dispatched == 1, "fresh demand failed")
		})
	}

	t.Run("cleanup_retry_foreign_busy_startup_failure_and_cancel_recovery", func(t *testing.T) {
		c, w, store := newFixture(t)
		mustDemand(t, c, 1)
		finishRun(w.run, "success")
		w.deleteErr = errors.New("delete unavailable")
		_, err := c.HandleDesiredRunnerCount(t.Context(), 0)
		must(t, err != nil, "expected cleanup failure")
		saved := mustLoad(t, store, testConfig)
		must(t, singleLease(saved) != nil, "cleanup obligation lost")
		c.state, w.deleteErr = saved, nil
		must(t, mustDemand(t, c, 1) == 0 && singleLease(c.state) == nil && w.dispatched == 1, "cleanup re-provisioned")

		for _, foreign := range []bool{false, true} {
			c2, w2, _ := newFixture(t)
			mustDemand(t, c2, 1)
			finishRun(w2.run, "success")
			if foreign {
				w2.runner.RunnerScaleSetID = 9
			} else {
				w2.busy = true
			}
			_, err := c2.HandleDesiredRunnerCount(t.Context(), 0)
			must(t, err != nil && w2.runner != nil && singleLease(c2.state) != nil, "unsafe cleanup allowed")
		}

		c3, w3, _ := newFixture(t)
		mustDemand(t, c3, 1)
		w3.run.DisplayTitle = "Runner bootstrap prototype"
		finishRun(w3.run, "startup_failure")
		_, err = c3.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil && strings.Contains(err.Error(), "concluded startup_failure") && singleLease(c3.state) == nil && w3.runner == nil && w3.secret == "" && w3.dispatched == 1, err)

		c4, w4, _ := newFixture(t)
		mustDemand(t, c4, 1)
		w4.run.DisplayTitle = ""
		done, err := c4.reconcile(t.Context(), true)
		must(t, err == nil && !done && w4.runner != nil && w4.secret != "" && w4.events[len(w4.events)-1] == "cancel", done, err)
		finishRun(w4.run, "cancelled")
		done, err = c4.reconcile(t.Context(), true)
		must(t, err == nil && done && singleLease(c4.state) == nil && w4.runner == nil && w4.secret == "" && w4.dispatched == 1 && w4.findCalls == 0, done, err)
	})
}

func TestPersistenceBarriersValidationAndDiagnostics(t *testing.T) {
	t.Run("save_barriers_and_cancellation", func(t *testing.T) {
		c, w, _ := newFixture(t)
		failure := errors.New("disk full")
		c.save = func(*state) error { return failure }
		_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, failure) && len(w.events) == 0, err, w.events)

		for failAt := 1; failAt <= 2; failAt++ {
			c, w, store := newFixture(t)
			writes := 0
			c.save = func(s *state) error {
				writes++
				if writes == failAt {
					return failure
				}
				return store.save(s)
			}
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, errors.Is(err, failure) && w.dispatched == 0, err, w.dispatched)
			saved := mustLoad(t, store, testConfig)
			must(t, failAt == 1 || singleLease(saved) != nil, "lost prior durable intent")
			c.state, c.save = saved, store.save
			if failAt == 2 {
				must(t, singleLease(saved).CleanupIntent, "failed dispatch intent not moved to cleanup")
				mustDemand(t, c, 1)
				must(t, singleLease(c.state) == nil && w.dispatched == 0 && w.runner == nil && w.secret == "", "failed intent resumed")
			} else {
				mustDemand(t, c, 1)
				must(t, w.dispatched == 1, "restart failed to resume")
			}
		}

		c2, w2, _ := newFixture(t)
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		_, err = c2.HandleDesiredRunnerCount(ctx, 1)
		must(t, errors.Is(err, context.Canceled) && singleLease(c2.state) == nil && len(w2.events) == 0, err)

		c3, w3, _ := newFixture(t)
		ctx3, cancel3 := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx3, c3)
		cancel3()
		_, err = loop.HandleDesiredRunnerCount(context.WithoutCancel(ctx3), 1)
		must(t, errors.Is(err, context.Canceled) && singleLease(c3.state) == nil && len(w3.events) == 0, err)
	})

	t.Run("sdk_diagnostics_legacy_journal_state_store_and_config", func(t *testing.T) {
		c, w, store := newFixture(t)
		w.generateErr = fmt.Errorf("response body private-jit: %w", context.DeadlineExceeded)
		_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil && !strings.Contains(err.Error(), "private-jit") && errors.Is(err, context.DeadlineExceeded), err)
		cfg, _ := json.Marshal(testConfig)
		old := fmt.Sprintf(`{"config":%s,"owner":%q,"scale_set_id":3,"leases":{%q:{"name":%q,"created":"2026-01-01T00:00:00Z","runner_id":7,"jit":"private-jit"}}}`, cfg, c.state.Owner, fixtureRunner, fixtureRunner)
		noErr(t, store.root.WriteFile("state.json", []byte(old), 0o600))
		_, err = store.load(testConfig)
		must(t, err != nil && !strings.Contains(err.Error(), "private-jit"), err)
		after, err := store.root.ReadFile("state.json")
		must(t, err == nil && string(after) == old, "legacy journal changed")

		dir := filepath.Join(t.TempDir(), "state")
		s, err := openStore(dir)
		noErr(t, err)
		_, err = openStore(dir)
		must(t, err != nil, "second owner admitted")
		saved := mustLoad(t, s, testConfig)
		l := &lease{Name: fixtureRunner, Created: time.Now().UTC(), RunnerID: 7, DispatchIntent: true}
		saved.Leases, saved.ScaleSetID = map[string]*lease{l.Name: l}, 3
		noErr(t, s.save(saved))
		info, err := os.Stat(filepath.Join(dir, "state.json"))
		must(t, err == nil && info.Mode().Perm() == 0o600, info, err)
		other := testConfig
		other.Repository = "other/repository"
		_, err = s.load(other)
		must(t, err != nil, "accepted mismatched state")
		noErr(t, s.Close())
		reopened, err := openStore(dir)
		noErr(t, err)
		defer reopened.Close()
		loaded := mustLoad(t, reopened, testConfig)
		must(t, *singleLease(loaded) == *l, "state did not survive reopen")
		data, _ := json.Marshal(loaded)
		noErr(t, os.WriteFile(filepath.Join(dir, "state.json"), append(data, []byte("{}")...), 0o600))
		_, err = reopened.load(testConfig)
		must(t, err != nil, "accepted trailing state")
		noErr(t, os.WriteFile(filepath.Join(dir, "state.json"), []byte(strings.Repeat(" ", (2<<20)+1)), 0o600))
		_, err = reopened.load(testConfig)
		must(t, err != nil && strings.Contains(err.Error(), "size limit"), err)
		noErr(t, reopened.root.Chmod("state.json", 0o644))
		_, err = reopened.load(testConfig)
		must(t, err != nil && strings.Contains(err.Error(), "private"), err)

		for _, target := range []string{`"ubuntu-24.04"`, `["self-hosted","linux","custom"]`} {
			c := testConfig
			c.Fallback = target
			noErr(t, c.validate())
		}
		for _, target := range []string{"", `null`, `[]`, `{}`, `[""]`, `"yieldd"`, `["linux","YIELDD"]`, `" ubuntu-24.04"`} {
			c := testConfig
			c.Fallback = target
			must(t, c.validate() != nil, "accepted", target)
		}
		for _, repo := range []string{"../escape", "example/.", "example/..", "EXAMPLE/INFRASTRUCTURE"} {
			c := testConfig
			c.Repository = repo
			must(t, c.validate() != nil, "accepted repo", repo)
		}
	})
}

func TestTransitionsInterleavingsAndFallbackLimits(t *testing.T) {
	for _, tc := range []struct {
		name string
		edit func(*lease)
	}{
		{"name", func(l *lease) { l.Name += "-other" }}, {"created", func(l *lease) { l.Created = l.Created.Add(time.Second) }},
		{"runner_id", func(l *lease) { l.RunnerID++ }}, {"run_id", func(l *lease) { l.RunID++ }},
		{"dispatch", func(l *lease) { l.DispatchIntent = false }}, {"to_local", func(l *lease) { l.Local = &localLease{Phase: localOffered} }},
	} {
		t.Run("hosted_transition/"+tc.name, func(t *testing.T) {
			c, _, store := newFixture(t)
			mustDemand(t, c, 1)
			orig := singleLease(c.state)
			next := *orig
			tc.edit(&next)
			must(t, c.assigned(orig.Name).replace(&next) != nil && *singleLease(mustLoad(t, store, c.state.Config)) == *orig && singleLease(c.state) == orig, "invalid transition committed")
		})
	}

	for _, tc := range []struct {
		name string
		edit func(*lease)
	}{
		{"slot", func(l *lease) { l.Local.Slot++ }}, {"device", func(l *lease) { l.Local.DeviceID = "other" }},
		{"phase", func(l *lease) { l.Local.Phase = localOffered }}, {"started", func(l *lease) { l.Local.JobStarted = false }},
		{"completed", func(l *lease) { l.Local.JobCompleted = false }}, {"wf_run", func(l *lease) { l.Local.WorkflowRunID = 999 }},
		{"to_hosted", func(l *lease) { l.Local = nil }},
	} {
		t.Run("local_transition/"+tc.name, func(t *testing.T) {
			c, _, store, req := localFixture(t)
			mustAccept(t, c, req)
			noErr(t, c.assigned(req.Runner).recordLocalJob(singleLease(c.state).RunnerID, 12345, true))
			orig := singleLease(c.state)
			next, local := *orig, *orig.Local
			next.Local = &local
			tc.edit(&next)
			must(t, c.assigned(req.Runner).replace(&next) != nil && *singleLease(mustLoad(t, store, c.state.Config)).Local == *orig.Local && singleLease(c.state) == orig, "invalid local transition")
		})
	}

	t.Run("cleanup_intent_old_callbacks_and_monotonic_completion", func(t *testing.T) {
		c, w, _ := newFixture(t)
		mustDemand(t, c, 1)
		a := c.assigned(singleLease(c.state).Name)
		must(t, a.cleanup(t.Context()) != nil && w.runner != nil && w.secret != "", "deleted without intent")
		noErr(t, a.beginCleanup("success"))
		next := *a.lease
		next.CleanupIntent = false
		must(t, a.replace(&next) != nil && singleLease(c.state).CleanupIntent, "cleanup intent revoked")

		c2, w2, _, old := localFixture(t)
		mustAccept(t, c2, old)
		oldID := singleLease(c2.state).RunnerID
		mustComplete(t, c2, old)
		w2.assignedJobs = 1
		c2.device.pollNow(old.Slot)
		mustDemand(t, c2, 1)
		cur := singleLease(c2.state)
		must(t, cur.Name != old.Runner, "reused identity")
		mustJobCompleted(t, c2, old.Runner, oldID, 0, "")
		mustJobStarted(t, c2, old.Runner, oldID, 0)
		mustComplete(t, c2, old)
		noErr(t, c2.declineDevice(old))
		_, err := c2.acceptDevice(t.Context(), old)
		must(t, err != nil && singleLease(c2.state) == cur && cur.Local.Phase == localOffered && !cur.Local.JobStarted, "late callback mutated new assignment")

		c3, _, _, req := localFixture(t)
		mustAccept(t, c3, req)
		l := singleLease(c3.state)
		mustJobCompleted(t, c3, l.Name, l.RunnerID, 0, "")
		mustJobStarted(t, c3, l.Name, l.RunnerID, 0)
		must(t, singleLease(c3.state).Local.JobStarted && singleLease(c3.state).Local.JobCompleted, "late start reopened completed job")
	})

	for _, events := range [][]string{
		{"accept", "decline", "expire"}, {"accept", "expire", "decline"},
		{"decline", "accept", "expire"}, {"decline", "expire", "accept"},
		{"expire", "accept", "decline"}, {"expire", "decline", "accept"},
	} {
		t.Run("interleaving/"+strings.Join(events, "-"), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _, req := localFixture(t)
				ctx, cancel := context.WithCancel(t.Context())
				loop := newCoordinatorLoop(ctx, c)
				startLoops(t, cancel, []*coordinatorLoop{loop})
				accepted := false
				for _, ev := range events {
					if ev == "expire" {
						time.Sleep(offerLifetime + time.Second)
						mustLoopDemand(t, loop, 1)
						continue
					}
					mustInvoke(t, loop, func(ctx context.Context) error {
						var err error
						if ev == "accept" {
							_, err = c.acceptDevice(ctx, req)
							accepted = err == nil
						} else {
							err = c.declineDevice(req)
						}
						var rej *deviceError
						if errors.As(err, &rej) && (rej.status == http.StatusGone || rej.status == http.StatusConflict) {
							return nil
						}
						return err
					})
				}
				synctest.Wait()
				must(t, accepted == (events[0] == "accept") && (accepted && w.dispatched == 0 || !accepted && w.dispatched == 1), accepted, w.events)
			})
		})
	}

	t.Run("fallback_limits_turn_budgets_and_identity_recovery", func(t *testing.T) {
		c, w, store := multipleFallbackFixture(t, 3)
		for want := 1; want <= 3; want++ {
			must(t, mustDemand(t, c, maximumAssignments) == want, want)
		}
		for range 3 {
			must(t, mustDemand(t, c, maximumAssignments) == 3 && w.dispatched == 3, w.dispatched)
		}
		saved := mustLoad(t, store, c.state.Config)
		must(t, len(saved.Leases) == 3, "fallback identities not persisted")
		c.state, c.maxFallbackRunners = saved, 1
		must(t, mustDemand(t, c, maximumAssignments) == 3 && w.dispatched == 3, "lowering cap mutated execution")
		finishRun(w.runs[c.state.Leases[c.names()[0]].RunID], "success")
		must(t, mustDemand(t, c, maximumAssignments) == 2, "independent cleanup failed")
		mustDemand(t, c, maximumAssignments)
		must(t, w.dispatched == 3 && len(w.runners) == 2, "lower cap admitted fallback")
		c.maxFallbackRunners = 3
		must(t, mustDemand(t, c, maximumAssignments) == 3 && w.dispatched == 4, "raising cap did not refill")

		c2, w2, _ := multipleFallbackFixture(t, 2)
		mustDemand(t, c2, 3)
		c2.device.pollNow(0)
		mustDemand(t, c2, 3)
		offer := mustOffer(t, c2.device, 0)
		noErr(t, c2.declineDevice(requestFor(offer)))
		must(t, mustDemand(t, c2, 3) == 2 && w2.dispatched == 2 && c2.state.Leases[offer.Runner].RunID != 0, "declined offer not converted")
		c2.device.pollNow(0)
		mustDemand(t, c2, 3)
		offer = mustOffer(t, c2.device, 0)
		noErr(t, c2.declineDevice(requestFor(offer)))
		must(t, mustDemand(t, c2, 3) == 2 && w2.dispatched == 2 && c2.state.Leases[offer.Runner] == nil, "declined offer retained above cap")

		c3, w3, _ := multipleFallbackFixture(t, maximumAssignments)
		c3.state.Config.LocalOnly, c3.state.Config.Fallback = true, ""
		must(t, mustDemand(t, c3, maximumAssignments) == 0 && w3.dispatched == 0 && len(w3.runners) == 0, "local-only used paid capacity")

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 3)
			c.device.pollNow(0)
			mustDemand(t, c, 3)
			noErr(t, c.declineDevice(requestFor(mustOffer(t, c.device, 0))))
			w.beforeGenerate = func() { time.Sleep(40 * time.Second) }
			for want := 1; want <= 3; want++ {
				ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
				started := time.Now()
				n, err := c.HandleDesiredRunnerCount(ctx, 3)
				cancel()
				must(t, err == nil && n == want && time.Since(started) == 40*time.Second, n, want, err, time.Since(started))
			}
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			demandN(t, c, 2, 2)
			names := c.names()
			first, second := c.state.Leases[names[0]], c.state.Leases[names[1]]
			w.runs[first.RunID].ID++
			w.runs[second.RunID].ID++
			w.runs[second.RunID].DisplayTitle = "Pending bootstrap metadata"
			finishRun(w.runs[second.RunID], "success")
			mustDemand(t, c, 2)
			must(t, c.paused != nil, "identity errors not retained")
			w.runs[first.RunID].ID = first.RunID
			time.Sleep(5 * time.Second)
			mustDemand(t, c, 2)
			must(t, c.paused != nil && len(c.state.Leases) == 2, "one verified cleared another")
			w.runs[second.RunID].ID = second.RunID
			time.Sleep(10 * time.Second)
			must(t, mustDemand(t, c, 2) == 1 && c.paused == nil && c.state.Leases[first.Name] != nil && w.dispatched == 2 && !slices.Contains(w.events, "cancel"), "verified recovery broke execution")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 3)
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 10)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, len(c.state.Leases) == 3 && w.dispatched == 3, w.dispatched)
				return nil
			})
		})
	})
}
