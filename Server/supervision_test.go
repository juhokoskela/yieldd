package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

// A reload gets a new coordinator loop and Scale Set session. Both loops use the same
// simulated provider so that leaking a registration or duplicating a dispatch is observable.
func openOnReload(p *platformCoordinator, w *fakeWorld, open func(context.Context) (listenerSession, error)) <-chan struct{} {
	opened := make(chan struct{}, 1)
	p.initialize = func(ctx context.Context, saved *state) error {
		if err := p.initializeLoop(ctx, saved, testToken, false, 1); err != nil {
			return err
		}
		p.loop.worker.runners, p.loop.worker.bootstrap = w, w
		p.newSession = func(ctx context.Context) (listenerSession, error) {
			p.scaleSetID = saved.ScaleSetID
			session, err := open(ctx)
			if err == nil {
				select {
				case opened <- struct{}{}:
				default:
				}
			}
			return session, err
		}
		return nil
	}
	return opened
}

func reloadWithDemand(p *platformCoordinator, w *fakeWorld, demand int) <-chan struct{} {
	return openOnReload(p, w, func(context.Context) (listenerSession, error) {
		return &controlledMessages{initial: demand}, nil
	})
}

type testSupervisor struct {
	done chan struct{}
	err  error
}

func runSupervisor(ctx context.Context, router *deviceRouter, p *platformCoordinator) *testSupervisor {
	run := &testSupervisor{done: make(chan struct{})}
	go func() {
		run.err = p.supervise(ctx, router)
		close(run.done)
	}()
	return run
}

func (r *testSupervisor) stopped(t *testing.T) error {
	t.Helper()
	select {
	case <-r.done:
		return r.err
	default:
		t.Fatal("supervisor is still running")
		return nil
	}
}

func superviseQueues(t *testing.T, ctx context.Context, cancel context.CancelFunc, router *deviceRouter, queues ...*platformCoordinator) func() {
	t.Helper()
	var runs []*testSupervisor
	for _, p := range queues {
		runs = append(runs, runSupervisor(ctx, router, p))
	}
	return func() {
		cancel()
		for _, run := range runs {
			<-run.done
			if run.err != nil && !onlyCancellation(run.err) {
				t.Error(run.err)
			}
		}
	}
}

func advanceTime(d time.Duration) {
	time.Sleep(d)
	synctest.Wait()
}

func deviceReply(t *testing.T, router *deviceRouter, action string, req deviceRequest, status int) string {
	t.Helper()
	r := requestDevice(router.deviceHandler(testToken), action, req)
	mustf(t, r.Code == status, "%s returned %d, want %d: %s", action, r.Code, status, r.Body)
	return r.Body.String()
}

func expectRenewal(t *testing.T, router *deviceRouter, req deviceRequest, want bool) {
	t.Helper()
	var auth deviceAuthorization
	noErr(t, json.Unmarshal([]byte(deviceReply(t, router, "renew", req, 200)), &auth))
	mustf(t, auth.Continue == want, "renewal for %s returned continue=%t, want %t", req.Runner, auth.Continue, want)
}

func completionSession(req deviceRequest, deleted *atomic.Int64) *controlledMessages {
	messages := make(chan *scaleset.RunnerScaleSetMessage, 1)
	messages <- &scaleset.RunnerScaleSetMessage{
		MessageID: 77, Statistics: &scaleset.RunnerScaleSetStatistic{},
		JobCompletedMessages: []*scaleset.JobCompleted{{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42, Result: "succeeded"}},
	}
	return &controlledMessages{messages: messages, delete: func(context.Context, int) error { deleted.Add(1); return nil }}
}

func TestSupervisorRestoresIssuedAndReleasesUnwrittenClaim(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 1)
		issued := issueLocal(t, c, 0, 1)
		sibling, _, _ := concurrentFixture(t, 0)
		sibling.device.pollNow(1)
		sibling.state.Config.Repository = "example/sibling"
		other := issueLocal(t, sibling, 1, 1)
		siblingClosed := false
		good := testPlatform(t, ctx, sibling, &controlledMessages{initial: 1, close: func(context.Context) error { siblingClosed = true; return nil }})
		bad := testPlatform(t, ctx, c, &controlledMessages{initial: 2})
		bad.store = store
		reloads := 0
		bad.initialize = func(ctx context.Context, saved *state) error {
			reloads++
			if err := bad.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			bad.loop.worker.runners, bad.loop.worker.bootstrap = w, w
			bad.newSession = func(context.Context) (listenerSession, error) {
				bad.scaleSetID = saved.ScaleSetID
				return &controlledMessages{initial: 1}, nil
			}
			return nil
		}
		router := mustRouter(t, bad.loop, good.loop)
		stableWake := bad.loop.capacityChanged
		router.queue.setPolling(2, true)
		router.queue.pollNow(2)
		c.save = func(*state) error { return errors.New("offer never reached disk") }
		defer superviseQueues(t, ctx, cancel, router, good, bad)()
		synctest.Wait()
		if router.queue.slots[2].owner != issued.Owner || router.queue.slots[2].offer != nil {
			t.Fatal("uncertain claim was lost or visible")
		}
		if body := strings.TrimSpace(deviceReply(t, router, "renew", issued, 503)); body != "coordinator is stopping; retry with the same recovery state" {
			t.Fatalf("unexpected suspended 503 body: %q", body)
		}
		deviceReply(t, router, "complete", issued, 503)
		unknown := issued
		unknown.Owner = "unknown"
		deviceReply(t, router, "renew", unknown, 409)
		// Simulate unreadable disk through every backoff step, including the cap.
		noErr(t, store.root.Rename("state.json", "saved.json"))
		for _, delay := range []time.Duration{5, 10, 20, 40, 60} {
			advanceTime(delay * time.Second)
			deviceReply(t, router, "renew", issued, 503)
			if reloads != 0 || router.queue.slots[0].owner != issued.Owner || router.queue.slots[2].owner != issued.Owner {
				t.Fatal("unreadable journal released reservations")
			}
			expectRenewal(t, router, other, true)
		}
		noErr(t, store.root.Rename("saved.json", "state.json"))
		advanceTime(60*time.Second - time.Nanosecond)
		deviceReply(t, router, "renew", issued, 503)
		advanceTime(time.Nanosecond)
		if reloads != 1 || bad.loop.capacityChanged != stableWake || siblingClosed || router.queue.slots[1].runner != other.Runner {
			t.Fatal("unexpected queue restart or slot loss", reloads, siblingClosed)
		}
		if slot, ok := router.queue.claim(other.Owner, "replacement"); !ok || slot != 2 {
			t.Fatal("unwritten claim not released to polling sibling", slot, ok)
		}
		expectRenewal(t, router, issued, true)
		deviceReply(t, router, "complete", issued, 200)
		if router.queue.slots[0].owner != "" {
			t.Fatal("restored completion retained reservation")
		}
	})
}

func TestSupervisorReturnsPermanentFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := newFixture(t)
		failure := errors.New("permanent registration failure")
		w.generateErr = failure
		p := testPlatform(t, t.Context(), c, &controlledMessages{initial: 1})
		router, err := newDeviceRouter("", []*coordinatorLoop{p.loop})
		noErr(t, err)
		started := time.Now()
		if err := p.supervise(t.Context(), router); !errors.Is(err, failure) || time.Since(started) != 0 {
			t.Fatal("permanent failure retried", err)
		}
	})
}

func TestTerminalQueueAcknowledgesReplayedCompletion(t *testing.T) {
	for _, fault := range []string{"lost_response", "directory_sync"} {
		t.Run(fault, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				c, w, store := concurrentFixture(t, 1)
				req := issueLocal(t, c, 0, 1)
				pause := errors.New("operator pause")
				c.paused = pause
				messages := make(chan *scaleset.RunnerScaleSetMessage, 1)
				p := testPlatform(t, ctx, c, &controlledMessages{initial: 1, messages: messages})
				p.store = store
				reopened := reloadWithDemand(p, w, 1)
				var blockReload atomic.Bool
				if fault == "directory_sync" {
					store.syncDir = func(dir *os.File) error {
						if blockReload.Load() {
							return syscall.EIO
						}
						return dir.Sync()
					}
					failJournalSave(c, store, true, func(s *state) bool { return len(s.Leases) == 0 })
				}

				sibling, _, _ := concurrentFixture(t, 0)
				sibling.state.Config.Repository = "example/sibling"
				sibling.state.Config.LocalOnly, sibling.state.Config.Fallback = true, ""
				good := testPlatform(t, ctx, sibling, &controlledMessages{initial: 1})
				router := mustRouter(t, p.loop, good.loop)
				defer superviseQueues(t, ctx, cancel, router, good)()
				run := runSupervisor(ctx, router, p)
				defer func() { cancel(); <-run.done }()
				synctest.Wait()

				if fault == "directory_sync" {
					deviceReply(t, router, "complete", req, 503)
					saved, err := store.read()
					noErr(t, err)
					must(t, len(saved.Leases) == 0, "final deletion did not reach rename")
					blockReload.Store(true)
					advanceTime(listenerRetryDelay)
					deviceReply(t, router, "complete", req, 503)
					blockReload.Store(false)
					advanceTime(2 * listenerRetryDelay)
				} else {
					deviceReply(t, router, "complete", req, 200)
					// A later demand callback stops the empty paused queue while the Mac
					// is still retrying its unacknowledged completion.
					messages <- &scaleset.RunnerScaleSetMessage{MessageID: 1, Statistics: &scaleset.RunnerScaleSetStatistic{}}
					synctest.Wait()
				}
				must(t, errors.Is(run.stopped(t), pause), "queue lost its permanent pause")
				deviceReply(t, router, "complete", req, 200)
				must(t, p.loop.ctx.Err() != nil, "unused replacement loop retained its context")

				for _, action := range []string{"renew", "accept", "decline"} {
					deviceReply(t, router, action, req, 503)
				}
				for _, alter := range []func(*deviceRequest){
					func(r *deviceRequest) { r.Owner = "unknown" },
					func(r *deviceRequest) { r.DeviceID = "another-device" },
					func(r *deviceRequest) { r.Runner = "invalid" },
				} {
					invalid := req
					alter(&invalid)
					deviceReply(t, router, "complete", invalid, 409)
				}
				invalidSlot := req
				invalidSlot.Slot = maximumAssignments
				deviceReply(t, router, "complete", invalidSlot, 400)

				var offer deviceOffer
				noErr(t, json.Unmarshal([]byte(deviceReply(t, router, "poll", deviceRequest{DeviceID: req.DeviceID, Slot: req.Slot}, 200)), &offer))
				must(t, offer.Owner == sibling.state.Owner && offer.Slot == req.Slot, "slot was not offered to healthy sibling", offer)
				next := requestFor(&offer)
				deviceReply(t, router, "accept", next, 200)
				deviceReply(t, router, "complete", req, 200)
				expectRenewal(t, router, next, true)
				select {
				case <-reopened:
					t.Fatal("terminal queue opened another Scale Set session")
				default:
				}
			})
		})
	}
}

func TestImmediateJournalFailuresKeepSupervisorBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		c, _, store := newFixture(t)
		p := testPlatform(t, ctx, c, &controlledMessages{})
		p.store, p.messages = store, nil
		attempts := make(chan time.Time, 1)
		fail := func(context.Context) (listenerSession, error) {
			attempts <- time.Now()
			return nil, &journalWriteError{errors.New("scale set ID write failed")}
		}
		p.newSession = fail
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.newSession = fail
			return nil
		}
		router, err := newDeviceRouter("", []*coordinatorLoop{p.loop})
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; !errors.Is(err, context.Canceled) {
				t.Error(err)
			}
		}()
		previous := <-attempts
		for i, seconds := range []time.Duration{5, 10, 20, 40, 60, 60} {
			next := <-attempts
			if delay := next.Sub(previous); delay != seconds*time.Second {
				t.Fatalf("attempt %d retried after %v", i+2, delay)
			}
			previous = next
		}
		synctest.Wait()
	})
}

func TestSupervisorRequiresDurabilityBarrierBeforeAcknowledgingCompletion(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 1)
		c.hostedDisabled = true
		req := issueLocal(t, c, 0, 1)
		mustJobStarted(t, c, req.Runner, 1, 42)
		var failSync atomic.Bool
		failSync.Store(true)
		var syncAttempts atomic.Int64
		store.syncDir = func(dir *os.File) error {
			syncAttempts.Add(1)
			if failSync.Load() {
				return syscall.EIO
			}
			return dir.Sync()
		}
		var deleted atomic.Int64
		p := testPlatform(t, ctx, c, completionSession(req, &deleted))
		p.store = store
		openOnReload(p, w, func(context.Context) (listenerSession, error) {
			return completionSession(req, &deleted), nil
		})
		router := mustRouter(t, p.loop)
		defer superviseQueues(t, ctx, cancel, router, p)()
		synctest.Wait()
		if deleted.Load() != 0 {
			t.Fatal("acknowledged completion despite failed directory sync")
		}
		// While syncDir keeps failing, reload must stay suspended and never acknowledge upstream.
		advanceTime(listenerRetryDelay)
		if deleted.Load() != 0 || syncAttempts.Load() < 2 {
			t.Fatalf("reload bypassed durability barrier: deleted=%d syncs=%d", deleted.Load(), syncAttempts.Load())
		}
		failSync.Store(false)
		advanceTime(2 * listenerRetryDelay)
		if deleted.Load() != 1 {
			t.Fatalf("expected completion acknowledgement after sync recovered, got deleted=%d", deleted.Load())
		}
	})
}

func TestColdStartupJournalSyncs(t *testing.T) {
	for _, tc := range []struct {
		name        string
		existing    bool
		migrate     bool
		recoverOnly bool
		wantSyncs   int
	}{
		{name: "create", wantSyncs: 1},
		{name: "change route", existing: true, migrate: true, wantSyncs: 1},
		{name: "reopen", existing: true, wantSyncs: 1},
		{name: "create for recovery", recoverOnly: true, wantSyncs: 1},
		{name: "change route for recovery", existing: true, migrate: true, recoverOnly: true, wantSyncs: 1},
		{name: "reopen for recovery", existing: true, recoverOnly: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			store, err := openStore(filepath.Join(t.TempDir(), "state"))
			noErr(t, err)
			defer store.Close()
			cfg := testConfig
			if tc.existing {
				noErr(t, store.save(&state{Config: cfg, Owner: testDevice, ScaleSetID: 7}))
			}
			if tc.migrate {
				cfg.Infrastructure = "example/new-infrastructure"
			}
			syncs := 0
			store.syncDir = func(dir *os.File) error {
				syncs++
				return dir.Sync()
			}
			p := &platformCoordinator{store: store}
			saved, err := p.loadState(cfg, tc.recoverOnly)
			noErr(t, err)
			noErr(t, p.startupJournalErr)
			durable, err := store.read()
			noErr(t, err)
			must(t, durable.Owner == saved.Owner && durable.Config.sameRoute(cfg), "journal identity or route changed")
			if tc.existing {
				must(t, durable.Owner == testDevice && durable.ScaleSetID == 7, "lost existing identity")
			}
			mustf(t, syncs == tc.wantSyncs, "synced the journal directory %d times, want %d", syncs, tc.wantSyncs)
		})
	}
}

func TestColdStartupUnwritableOfferDefersToSupervisionWithoutBlockingSibling(t *testing.T) {
	c, w, store, req := localFixture(t)
	dir := store.root.Name()
	noErr(t, store.Close())
	noErr(t, os.Chmod(dir, 0o500))
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })

	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		bad, err := openPlatformCoordinator(ctx, c.state.Config, dir, "test-token", false, 1)
		if err != nil {
			t.Fatalf("unwritable startup offer aborted all queues: %v", err)
		}
		defer closeCoordinators(bad)
		if !isJournalWrite(bad.startupJournalErr) {
			t.Fatalf("expected startupJournalErr, got %v", bad.startupJournalErr)
		}
		reloadWithDemand(bad, w, 0)
		sibling, _, _ := concurrentFixture(t, 0)
		sibling.device.pollNow(1)
		sibling.state.Config.Repository = "example/sibling"
		other := issueLocal(t, sibling, 1, 1)
		good := testPlatform(t, ctx, sibling, &controlledMessages{initial: 1})
		router := mustRouter(t, bad.loop, good.loop)
		if router.queue.slots[0].offer == nil {
			t.Fatal("expected offer before suspend")
		}
		router.suspend(bad.loop.worker.state.Owner)
		if router.queue.slots[0].offer != nil {
			t.Fatal("suspend left stale offer on slot")
		}
		if offer := router.queue.pollNow(0); offer != nil {
			t.Fatalf("suspended queue exposed stale offer: %+v", offer)
		}
		if router.queue.slots[0].owner != req.Owner {
			t.Fatal("suspended queue lost slot reservation before dropOffers succeeded")
		}
		defer superviseQueues(t, ctx, cancel, router, good, bad)()
		synctest.Wait()
		expectRenewal(t, router, other, true)
		deviceReply(t, router, "accept", req, 503)
		noErr(t, os.Chmod(dir, 0o700))
		advanceTime(listenerRetryDelay)
		saved, err := bad.store.read()
		if err != nil || saved.Leases[req.Runner] != nil {
			t.Fatalf("reloaded queue did not drop startup offer: leases=%v err=%v", saved, err)
		}
		if router.queue.slots[0].owner != "" {
			t.Fatal("reloaded queue did not release dropped offer slot")
		}
	})
}

func TestSupervisorRetriesFailedSessionCloseBeforeOpeningReplacement(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 1)
		req := issueLocal(t, c, 0, 1)
		var closeAttempts atomic.Int64
		releaseClose := make(chan struct{})
		oldSession := &controlledMessages{
			initial: 1,
			close: func(ctx context.Context) error {
				if closeAttempts.Add(1) == 1 {
					return context.DeadlineExceeded
				}
				select {
				case <-releaseClose:
					return nil
				case <-ctx.Done():
					return ctx.Err()
				}
			},
		}
		p := testPlatform(t, ctx, c, oldSession)
		p.store = store
		var opened atomic.Int64
		openOnReload(p, w, func(context.Context) (listenerSession, error) {
			if closeAttempts.Load() < 2 {
				t.Error("opened replacement session before retrying old session close")
			}
			opened.Add(1)
			return &controlledMessages{initial: 1}, nil
		})
		router := mustRouter(t, p.loop)
		c.save = func(*state) error { return errors.New("trigger reload") }
		defer superviseQueues(t, ctx, cancel, router, p)()
		synctest.Wait()
		if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
			t.Fatal("expected journal write error")
		}
		synctest.Wait()
		if closeAttempts.Load() != 1 {
			t.Fatalf("expected 1 failed close attempt after run exit, got %d", closeAttempts.Load())
		}
		advanceTime(listenerRetryDelay)
		if closeAttempts.Load() != 2 || opened.Load() != 0 {
			t.Fatalf("expected old session close retry blocking replacement open: closes=%d opened=%d", closeAttempts.Load(), opened.Load())
		}
		expectRenewal(t, router, req, true)
		close(releaseClose)
		synctest.Wait()
		if closeAttempts.Load() != 2 || opened.Load() != 1 {
			t.Fatalf("expected old session close retry before opening replacement: closes=%d opened=%d", closeAttempts.Load(), opened.Load())
		}
	})
}

func TestCloseSessionTreatsNotFoundAsClosed(t *testing.T) {
	cases := []struct {
		name      string
		err       error
		wantClear bool
	}{
		{
			name:      "session-delete-404-with-reason",
			err:       errors.New(`request DELETE https://example/_apis/distributedtask/pools/0/scalesets/3/sessions/1 failed(status="404 Not Found"): unexpected status code 404 Not Found`),
			wantClear: true,
		},
		{
			name:      "session-delete-404-without-reason",
			err:       errors.New(`request DELETE https://example/_apis/distributedtask/pools/0/scalesets/3/sessions/1 failed(status="404"): unexpected status code 404: unknown error`),
			wantClear: true,
		},
		{
			name:      "token-refresh-post-404-retained",
			err:       errors.New(`request POST https://api.github.com/repos/example/app/actions/runners/registration-token failed(status="404 Not Found"): unexpected status code 404 Not Found`),
			wantClear: false,
		},
		{
			name:      "session-delete-500-with-404-body-retained",
			err:       errors.New(`request DELETE https://example/_apis/distributedtask/pools/0/scalesets/3/sessions/1 failed(status="500 Internal Server Error"): unexpected status code 500 Internal Server Error: unexpected status code 404 Not Found status="404 Not Found"`),
			wantClear: false,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			p := &platformCoordinator{
				session: &controlledMessages{
					close: func(context.Context) error { return tc.err },
				},
			}
			err := p.closeSession(t.Context())
			if tc.wantClear {
				if err != nil || p.session != nil {
					t.Fatalf("expected session close to clear handle: err=%v session=%v", err, p.session)
				}
			} else if err == nil || p.session == nil {
				t.Fatalf("expected non-session 404 to retain handle: err=%v session=%v", err, p.session)
			}
		})
	}
}

func TestColdStartupRequiresDurabilityBarrierBeforeAcknowledgingCompletion(t *testing.T) {
	c, w, store := concurrentFixture(t, 1)
	req := issueLocal(t, c, 0, 1)
	mustJobStarted(t, c, req.Runner, 1, 42)
	store.syncDir = func(*os.File) error { return syscall.EIO }
	if err := c.HandleJobCompleted(t.Context(), &scaleset.JobCompleted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42, Result: "succeeded"}); !isJournalWrite(err) {
		t.Fatalf("expected journal write error on completion sync: %v", err)
	}
	dir := store.root.Name()
	noErr(t, store.Close())
	// Make directory read-only so cold-start durability barrier fails even with zero offers.
	noErr(t, os.Chmod(dir, 0o500))
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })

	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		p, err := openPlatformCoordinator(ctx, c.state.Config, dir, "test-token", false, 1)
		if err != nil {
			t.Fatalf("cold start aborted instead of suspending: %v", err)
		}
		defer closeCoordinators(p)
		if !isJournalWrite(p.startupJournalErr) {
			t.Fatalf("expected startupJournalErr without offers, got %v", p.startupJournalErr)
		}
		var deleted atomic.Int64
		p.loop.worker.hostedDisabled = true
		openOnReload(p, w, func(context.Context) (listenerSession, error) {
			return completionSession(req, &deleted), nil
		})
		router := mustRouter(t, p.loop)
		router.suspend(p.loop.worker.state.Owner)
		defer superviseQueues(t, ctx, cancel, router, p)()
		advanceTime(listenerRetryDelay)
		if deleted.Load() != 0 {
			t.Fatal("cold start acknowledged completion without durability barrier")
		}
		noErr(t, os.Chmod(dir, 0o700))
		advanceTime(2 * listenerRetryDelay)
		if deleted.Load() != 1 {
			t.Fatalf("expected completion acknowledgement after durability recovered, got %d", deleted.Load())
		}
	})
}

func TestRunHidesStaleOffersWhileSessionCloseBlocks(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, _, store := concurrentFixture(t, 2)
		issued, offer := issuedWithSiblingOffer(t, c, 2)
		mustJobStarted(t, c, issued.Runner, 1, 9)
		closeStarted := make(chan struct{})
		releaseClose := make(chan struct{})
		session := &controlledMessages{
			initial: 2,
			close: func(ctx context.Context) error {
				close(closeStarted)
				select {
				case <-releaseClose:
					return nil
				case <-ctx.Done():
					return ctx.Err()
				}
			},
		}
		p := testPlatform(t, ctx, c, session)
		p.store = store
		router := mustRouter(t, p.loop)
		must(t, mustOffer(t, router.queue, 1).Runner == offer.Runner, "issued sibling offer lost before journal failure")
		c.save = func(*state) error { return syscall.ENOSPC }
		runDone := make(chan error, 1)
		go func() { runDone <- p.run(ctx, false) }()
		synctest.Wait()
		if err := p.loop.HandleJobCompleted(ctx, &scaleset.JobCompleted{RunnerID: 1, RunnerName: issued.Runner, WorkflowRunID: 9, Result: "succeeded"}); !isJournalWrite(err) {
			t.Fatalf("expected journal write error, got %v", err)
		}
		<-closeStarted
		synctest.Wait()
		// Even while session.Close is blocked, /v1/poll must not see the stale offer,
		// while slot 0's durable reservation must stay intact.
		if offer := router.queue.pollNow(1); offer != nil {
			t.Fatalf("poll returned stale offer while Close was blocked: %+v", offer)
		}
		router.queue.mu.Lock()
		reservedOwner, reservedRunner := router.queue.slots[0].owner, router.queue.slots[0].runner
		router.queue.mu.Unlock()
		if reservedOwner != c.state.Owner || reservedRunner != issued.Runner {
			t.Fatalf("durable reservation lost while Close was blocked: owner=%q runner=%q", reservedOwner, reservedRunner)
		}
		close(releaseClose)
		if err := <-runDone; !isJournalWrite(err) {
			t.Fatalf("expected journal write error from run, got %v", err)
		}
	})
}

func TestFailedRouteMigrationReloadPreservesScaleSetID(t *testing.T) {
	for _, journal := range []string{"missing", "changed scale set"} {
		t.Run(journal, func(t *testing.T) {
			c, _, store := newFixture(t)
			dir := store.root.Name()
			noErr(t, store.Close())
			route := c.state.Config
			route.Fallback = `"other-provider"`
			noErr(t, os.Chmod(dir, 0o500))
			p, err := openPlatformCoordinator(t.Context(), route, dir, testToken, false, 1)
			noErr(t, os.Chmod(dir, 0o700))
			noErr(t, err)
			defer closeCoordinators(p)
			previous := p.loop.worker
			must(t, isJournalWrite(p.startupJournalErr) && p.pendingInitialSave && previous.state.ScaleSetID == c.state.ScaleSetID, "expected pending migration with known scale set")
			router := mustRouter(t, p.loop)
			if journal == "missing" {
				noErr(t, p.store.root.Remove("state.json"))
			} else {
				changed := *c.state
				changed.ScaleSetID++
				noErr(t, p.store.save(&changed))
			}
			err = p.reload(t.Context(), router, previous)
			mustf(t, err != nil, "reload accepted scale set %d, previously %d", p.loop.worker.state.ScaleSetID, c.state.ScaleSetID)

			noErr(t, p.store.save(c.state))
			noErr(t, p.reload(t.Context(), router, previous))
			saved, err := p.store.read()
			noErr(t, err)
			must(t, saved.Owner == c.state.Owner && saved.ScaleSetID == c.state.ScaleSetID && saved.Config == route, "valid route migration did not recover", saved)
		})
	}
}

func TestColdStartupFreshUnwritableQueueSuspendsWithoutBlockingSibling(t *testing.T) {
	badDir, goodDir := t.TempDir(), t.TempDir()
	noErr(t, os.Chmod(goodDir, 0o700))
	// Pre-create coordinator.lock with no state.json, then make the directory read-only.
	lockPath := filepath.Join(badDir, "coordinator.lock")
	noErr(t, os.WriteFile(lockPath, nil, 0o600))
	noErr(t, os.Chmod(badDir, 0o500))
	t.Cleanup(func() { _ = os.Chmod(badDir, 0o700) })

	badCfg := config{Repository: "example/fresh-bad", Platform: "linux", DeviceID: testDevice, LocalOnly: true}
	goodCfg := config{Repository: "example/fresh-good", Platform: "linux", DeviceID: testDevice, LocalOnly: true}

	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		bad, err := openPlatformCoordinator(ctx, badCfg, badDir, "test-token", false, 1)
		if err != nil {
			t.Fatalf("fresh unwritable queue aborted startup: %v", err)
		}
		defer closeCoordinators(bad)
		if !isJournalWrite(bad.startupJournalErr) || !bad.pendingInitialSave {
			t.Fatalf("expected pending startup journal error, got err=%v pending=%v", bad.startupJournalErr, bad.pendingInitialSave)
		}
		initialOwner := bad.loop.worker.state.Owner
		good, err := openPlatformCoordinator(ctx, goodCfg, goodDir, "test-token", false, 1)
		if err != nil {
			t.Fatalf("healthy sibling failed to open: %v", err)
		}
		defer closeCoordinators(good)
		if good.startupJournalErr != nil {
			t.Fatalf("unexpected startup error on healthy sibling: %v", good.startupJournalErr)
		}

		badReady := openOnReload(bad, &fakeWorld{}, func(context.Context) (listenerSession, error) {
			bad.scaleSetID = 11
			return &controlledMessages{}, nil
		})
		goodReady := make(chan struct{}, 1)
		goodWorld := &fakeWorld{}
		good.loop.worker.runners, good.loop.worker.bootstrap = goodWorld, goodWorld
		good.newSession = func(context.Context) (listenerSession, error) {
			good.scaleSetID = 12
			select {
			case goodReady <- struct{}{}:
			default:
			}
			return &controlledMessages{initial: 0}, nil
		}

		router := mustRouter(t, bad.loop, good.loop)
		router.suspend(initialOwner)

		defer superviseQueues(t, ctx, cancel, router, bad, good)()
		synctest.Wait()
		recvWake(t, goodReady, "healthy sibling did not serve while fresh queue was suspended")
		select {
		case <-badReady:
			t.Fatal("suspended fresh queue opened a session before write access was restored")
		default:
		}

		noErr(t, os.Chmod(badDir, 0o700))
		advanceTime(listenerRetryDelay)
		recvWake(t, badReady, "fresh queue did not join after write access was restored")
		saved, err := bad.store.read()
		if err != nil {
			t.Fatalf("expected persisted state.json after reload, got %v", err)
		}
		if saved.Owner != initialOwner || !saved.Config.sameRoute(badCfg) {
			t.Fatalf("persisted journal changed owner or route: got owner=%q cfg=%+v want owner=%q", saved.Owner, saved.Config, initialOwner)
		}
	})
}
