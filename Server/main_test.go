package main

import (
	"context"
	"errors"
	"fmt"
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

type interruptedCleanup struct {
	*fakeWorld
	started chan struct{}
}

func TestFailedQueueAndItsRestartLeaveSiblingServing(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		failed, broken, store := newFixture(t)
		healthy, world, _ := newFixture(t)
		healthy.state.Config.Repository = "example/healthy"
		broken.generateErr = context.DeadlineExceeded
		bad := testPlatform(t, ctx, failed, &controlledMessages{initial: 1})
		good := testPlatform(t, ctx, healthy, &controlledMessages{})
		if _, err := newDeviceRouter("", []*coordinatorLoop{bad.loop, good.loop}); err != nil {
			t.Fatal(err)
		}
		results := make(chan error, 2)
		failedResult := make(chan error, 1)
		go func() {
			err := bad.run(ctx, false)
			failedResult <- err
			results <- err
		}()
		go func() { results <- good.run(ctx, false) }()
		allDone := make(chan error, 1)
		go func() { allDone <- waitForCoordinators(results, 2, false) }()
		if err := <-failedResult; !errors.Is(err, context.DeadlineExceeded) {
			t.Fatal("registration failure lost", err)
		}
		synctest.Wait()
		select {
		case err := <-allDone:
			t.Fatal("healthy sibling stopped", err)
		default:
		}
		saved, err := store.load(failed.state.Config)
		if err != nil || singleLease(saved) == nil || singleLease(saved).RunnerID != 0 {
			t.Fatal("uncertain registration journal lost", saved, err)
		}
		failed.state = saved
		broken.generateErr = nil
		restarted := testPlatform(t, ctx, failed, &controlledMessages{initial: 1})
		restartDone := make(chan error, 1)
		go func() { restartDone <- restarted.run(ctx, false) }()
		synctest.Wait()
		if err := restarted.loop.invoke(t.Context(), func(context.Context) error {
			if len(failed.state.Leases) != 0 || broken.dispatched != 0 {
				return errors.New("restart replayed registration")
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		restarted.cancel()
		if err := <-restartDone; err != nil {
			t.Fatal(err)
		}
		if n, err := good.loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 1 || world.dispatched != 1 {
			t.Fatal("sibling cannot provision after failure and restart", n, err)
		}
		if err := good.loop.invoke(t.Context(), func(context.Context) error {
			world.run.Status, world.run.Conclusion = "completed", "success"
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		if n, err := good.loop.HandleDesiredRunnerCount(t.Context(), 0); err != nil || n != 0 {
			t.Fatal("sibling cannot clean up", n, err)
		}
		cancel()
		if err := <-allDone; !errors.Is(err, context.DeadlineExceeded) {
			t.Fatal("original queue failure not reported at shutdown", err)
		}
	})
}

func TestFailedQueueLeavesFIFOButRetainsIssuedReservation(t *testing.T) {
	c, _, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	c.device.wait(c.state.Owner)
	failure := errors.New("journal unavailable")
	c.save = func(*state) error { return failure }
	stream := &controlledMessages{initial: 1, messages: make(chan *scaleset.RunnerScaleSetMessage, 1)}
	stream.messages <- &scaleset.RunnerScaleSetMessage{
		MessageID: 1, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 1},
		JobStartedMessages: []*scaleset.JobStarted{{RunnerName: request.Runner, RunnerID: singleLease(c.state).RunnerID}},
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	p := testPlatform(t, ctx, c, stream)
	if err := p.run(ctx, false); !errors.Is(err, failure) {
		t.Fatal("journal failure not surfaced", err)
	}
	if len(c.device.waiting) != 0 || c.device.slots[0].owner != c.state.Owner || singleLease(c.state) == nil {
		t.Fatal("failed worker lost its reservation or retained a waiting entry")
	}
}

func (f *interruptedCleanup) deleteSecret(ctx context.Context, _ string) error {
	close(f.started)
	<-ctx.Done()
	return ctx.Err()
}

func TestInterruptedRecoveryReturnsFailureWithLeaseRetained(t *testing.T) {
	c, world, store := newFixture(t)
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	world.run.Status = "completed"
	cleanup := &interruptedCleanup{fakeWorld: world, started: make(chan struct{})}
	c.bootstrap = cleanup
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	worker := &platformCoordinator{loop: newCoordinatorLoop(ctx, c)}
	results := make(chan error, 1)
	go func() { results <- worker.run(ctx, true) }()
	select {
	case <-cleanup.started:
	case <-ctx.Done():
		t.Fatal("recovery did not reach cleanup", ctx.Err())
	}
	cancel()
	if err := waitForCoordinators(results, 1, true); !errors.Is(err, context.Canceled) {
		t.Fatal("interrupted recovery reported success", err)
	}
	saved, err := store.load(testConfig)
	if err != nil || singleLease(saved) == nil || !singleLease(saved).CleanupIntent {
		t.Fatal("cleanup obligation lost", saved, err)
	}
}

func TestCoordinatorShutdownIgnoresOnlyCancellationOutsideRecovery(t *testing.T) {
	failure := errors.New("cleanup failed")
	for _, recoverOnly := range []bool{false, true} {
		results := make(chan error, 3)
		results <- context.Canceled
		results <- context.DeadlineExceeded
		results <- failure
		err := waitForCoordinators(results, 3, recoverOnly)
		if !errors.Is(err, failure) || errors.Is(err, context.Canceled) != recoverOnly || !errors.Is(err, context.DeadlineExceeded) {
			t.Fatal("incorrect shutdown result", recoverOnly, err)
		}
	}
}

func TestTargetedRecoveryLeavesOtherQueueAlone(t *testing.T) {
	first, _, _, req := localFixture(t)
	sibling, world, _ := multipleFallbackFixture(t, 1)
	sibling.device.pollNow(0)
	if _, err := sibling.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		t.Fatal(err)
	}
	other := requestFor(sibling.device.pollNow(0))
	// A second lease in the selected queue must never enter reconciliation.
	name := "yieldd-bootstrap-00000000-0000-0000-0000-000000000001"
	healthy := &assignment{coordinator: sibling}
	if err := healthy.replace(&lease{Name: name, Created: time.Now().UTC()}); err != nil {
		t.Fatal(err)
	}
	if err := healthy.provisionHosted(t.Context()); err != nil {
		t.Fatal(err)
	}
	sibling.state.Config.Repository = "example/yieldd-bootstrap-sibling"
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if err := sibling.assigned(other.Runner).recover(ctx); !errors.Is(err, context.Canceled) || sibling.assigned(other.Runner).lease.CleanupIntent {
		t.Fatal("canceled recovery changed the target", err)
	}
	if err := sibling.assigned(other.Runner).recover(t.Context()); err != nil {
		t.Fatal(err)
	}
	if sibling.assigned(other.Runner).lease != nil || first.assigned(req.Runner).lease == nil || sibling.assigned(name).lease == nil || world.getCalls != 0 {
		t.Fatal("wrong recovery scope")
	}
}

func TestTargetedRecoveryCannotInitializeOrRewriteQueues(t *testing.T) {
	dir := t.TempDir()
	cfg := testConfig
	path := filepath.Join(dir, queueDirectory(cfg))
	store, err := openStore(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.load(cfg); err != nil {
		t.Fatal(err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(path, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	cfg.Fallback = "\"changed\""
	other := cfg
	other.Repository = "example/missing"
	for _, queue := range []string{cfg.Repository, other.Repository, "wrong/queue"} {
		if err := recoverAssignment(t.Context(), dir, []config{cfg, other}, queue+"/linux/"+fixtureRunner, "unused"); err == nil {
			t.Fatal("accepted nonexistent target", queue)
		}
	}
	after, err := os.ReadFile(filepath.Join(path, "state.json"))
	if err != nil || string(after) != string(data) {
		t.Fatal("recovery changed route", err)
	}
	if _, err := os.Stat(filepath.Join(dir, queueDirectory(other))); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("recovery created queue", err)
	}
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
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{bad.loop, good.loop})
		if err != nil {
			t.Fatal(err)
		}
		handler := router.deviceHandler(strings.Repeat("x", 32))
		stableWake := bad.loop.capacityChanged
		read := func(req deviceRequest, action string, code int) string {
			t.Helper()
			out := requestDevice(handler, action, req)
			if out.Code != code {
				t.Fatalf("%s returned %d: %s", action, out.Code, out.Body)
			}
			return out.Body.String()
		}
		router.queue.setPolling(2, true)
		router.queue.pollNow(2)
		c.save = func(*state) error { return errors.New("offer never reached disk") }
		goodDone, badDone := make(chan error, 1), make(chan error, 1)
		go func() { goodDone <- good.supervise(ctx, router) }()
		go func() { badDone <- bad.supervise(ctx, router) }()
		defer func() {
			cancel()
			for _, done := range []chan error{goodDone, badDone} {
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}
		}()
		synctest.Wait()
		if router.queue.slots[2].owner != issued.Owner || router.queue.slots[2].offer != nil {
			t.Fatal("uncertain claim was lost or visible")
		}
		if body := strings.TrimSpace(read(issued, "renew", 503)); body != "coordinator is stopping; retry with the same recovery state" {
			t.Fatalf("unexpected suspended 503 body: %q", body)
		}
		read(issued, "complete", 503)
		unknown := issued
		unknown.Owner = "unknown"
		read(unknown, "renew", 409)
		// Simulate unreadable disk through every backoff step, including the cap.
		if err := store.root.Rename("state.json", "saved.json"); err != nil {
			t.Fatal(err)
		}
		for _, delay := range []time.Duration{5, 10, 20, 40, 60} {
			time.Sleep(delay * time.Second)
			synctest.Wait()
			read(issued, "renew", 503)
			if reloads != 0 || router.queue.slots[0].owner != issued.Owner || router.queue.slots[2].owner != issued.Owner {
				t.Fatal("unreadable journal released reservations")
			}
			if body := read(other, "renew", 200); !strings.Contains(body, `"continue":true`) {
				t.Fatal(body)
			}
		}
		if err := store.root.Rename("saved.json", "state.json"); err != nil {
			t.Fatal(err)
		}
		time.Sleep(60*time.Second - time.Nanosecond)
		synctest.Wait()
		read(issued, "renew", 503)
		time.Sleep(time.Nanosecond)
		synctest.Wait()
		if reloads != 1 || bad.loop.capacityChanged != stableWake || siblingClosed || router.queue.slots[1].runner != other.Runner {
			t.Fatal("unexpected queue restart or slot loss", reloads, siblingClosed)
		}
		if slot, ok := router.queue.claim(other.Owner, "replacement"); !ok || slot != 2 {
			t.Fatal("unwritten claim not released to polling sibling", slot, ok)
		}
		if body := read(issued, "renew", 200); !strings.Contains(body, `"continue":true`) {
			t.Fatal(body)
		}
		read(issued, "complete", 200)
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
		if err != nil {
			t.Fatal(err)
		}
		started := time.Now()
		if err := p.supervise(t.Context(), router); !errors.Is(err, failure) || time.Since(started) != 0 {
			t.Fatal("permanent failure retried", err)
		}
	})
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
		if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42}); err != nil {
			t.Fatal(err)
		}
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
		completionMessage := func() *scaleset.RunnerScaleSetMessage {
			return &scaleset.RunnerScaleSetMessage{
				MessageID:  77,
				Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 0},
				JobCompletedMessages: []*scaleset.JobCompleted{{
					RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42, Result: "succeeded",
				}},
			}
		}
		makeSession := func() *controlledMessages {
			msgs := make(chan *scaleset.RunnerScaleSetMessage, 1)
			msgs <- completionMessage()
			return &controlledMessages{
				initial:  0,
				messages: msgs,
				delete:   func(context.Context) error { deleted.Add(1); return nil },
			}
		}
		p := testPlatform(t, ctx, c, makeSession())
		p.store = store
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.newSession = func(context.Context) (listenerSession, error) {
				p.scaleSetID = saved.ScaleSetID
				return makeSession(), nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
		synctest.Wait()
		if deleted.Load() != 0 {
			t.Fatal("acknowledged completion despite failed directory sync")
		}
		// While syncDir keeps failing, reload must stay suspended and never acknowledge upstream.
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		if deleted.Load() != 0 || syncAttempts.Load() < 2 {
			t.Fatalf("reload bypassed durability barrier: deleted=%d syncs=%d", deleted.Load(), syncAttempts.Load())
		}
		failSync.Store(false)
		time.Sleep(2 * listenerRetryDelay)
		synctest.Wait()
		if deleted.Load() != 1 {
			t.Fatalf("expected completion acknowledgement after sync recovered, got deleted=%d", deleted.Load())
		}
	})
}

func TestSupervisorReloadPreservesHostedDisableCooldownAndPause(t *testing.T) {
	t.Run("hosted-disabled-and-rate-limit", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 0)
			w.dispatchErr = &apiError{422}
			requireDemand(t, c, 1)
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
			reloaded := make(chan struct{}, 1)
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					select {
					case reloaded <- struct{}{}:
					default:
					}
					return &controlledMessages{initial: 2}, nil
				}
				return nil
			}
			router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			c.save = func(*state) error { return errors.New("local event write failed") }
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			defer func() {
				cancel()
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}()
			synctest.Wait()
			if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: runnerID, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
				t.Fatal("expected journal write error")
			}
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			<-reloaded
			synctest.Wait()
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
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					return &controlledMessages{initial: 1}, nil
				}
				return nil
			}
			router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			c.save = func(*state) error { return errors.New("transient journal write failure") }
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			synctest.Wait()
			if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
				t.Fatal("expected journal write error")
			}
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			if !errors.Is(p.loop.worker.paused, permanent) {
				t.Fatalf("reload cleared permanent pause: %v", p.loop.worker.paused)
			}
			if err := router.invoke(ctx, req, func(ctx context.Context, worker *coordinator) error {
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

func TestColdStartupUnwritableOfferDefersToSupervisionWithoutBlockingSibling(t *testing.T) {
	c, w, store, req := localFixture(t)
	dir := store.root.Name()
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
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
		bad.initialize = func(ctx context.Context, saved *state) error {
			if err := bad.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			bad.loop.worker.runners, bad.loop.worker.bootstrap = w, w
			bad.newSession = func(context.Context) (listenerSession, error) {
				bad.scaleSetID = saved.ScaleSetID
				return &controlledMessages{initial: 0}, nil
			}
			return nil
		}
		sibling, _, _ := concurrentFixture(t, 0)
		sibling.device.pollNow(1)
		sibling.state.Config.Repository = "example/sibling"
		other := issueLocal(t, sibling, 1, 1)
		good := testPlatform(t, ctx, sibling, &controlledMessages{initial: 1})
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{bad.loop, good.loop})
		if err != nil {
			t.Fatal(err)
		}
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
		handler := router.deviceHandler(strings.Repeat("x", 32))
		goodDone, badDone := make(chan error, 1), make(chan error, 1)
		go func() { goodDone <- good.supervise(ctx, router) }()
		go func() { badDone <- bad.supervise(ctx, router) }()
		defer func() {
			cancel()
			for _, done := range []chan error{goodDone, badDone} {
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}
		}()
		synctest.Wait()
		if out := requestDevice(handler, "renew", other); out.Code != 200 {
			t.Fatalf("sibling stopped serving: %d %s", out.Code, out.Body)
		}
		if out := requestDevice(handler, "accept", req); out.Code != 503 {
			t.Fatalf("expected 503 while startup dir unwritable: %d %s", out.Code, out.Body)
		}
		if err := os.Chmod(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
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
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.newSession = func(context.Context) (listenerSession, error) {
				if closeAttempts.Load() < 2 {
					t.Error("opened replacement session before retrying old session close")
				}
				opened.Add(1)
				p.scaleSetID = saved.ScaleSetID
				return &controlledMessages{initial: 1}, nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		c.save = func(*state) error { return errors.New("trigger reload") }
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
		synctest.Wait()
		if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
			t.Fatal("expected journal write error")
		}
		synctest.Wait()
		if closeAttempts.Load() != 1 {
			t.Fatalf("expected 1 failed close attempt after run exit, got %d", closeAttempts.Load())
		}
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		if closeAttempts.Load() != 2 || opened.Load() != 0 {
			t.Fatalf("expected old session close retry blocking replacement open: closes=%d opened=%d", closeAttempts.Load(), opened.Load())
		}
		// Local renewals must work immediately after journal reload even while Close is blocked.
		if err := router.invokeRenewal(ctx, req, func(ctx context.Context, worker *coordinator) error {
			auth, err := worker.renewDevice(ctx, req)
			if err != nil || !auth.Continue {
				return fmt.Errorf("renewal failed while session close was blocked: %+v %v", auth, err)
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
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
	if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42}); err != nil {
		t.Fatal(err)
	}
	store.syncDir = func(*os.File) error { return syscall.EIO }
	if err := c.HandleJobCompleted(t.Context(), &scaleset.JobCompleted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42, Result: "succeeded"}); !isJournalWrite(err) {
		t.Fatalf("expected journal write error on completion sync: %v", err)
	}
	dir := store.root.Name()
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	// Make directory read-only so cold-start durability barrier fails even with zero offers.
	if err := os.Chmod(dir, 0o500); err != nil {
		t.Fatal(err)
	}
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
		makeSession := func() *controlledMessages {
			msgs := make(chan *scaleset.RunnerScaleSetMessage, 1)
			msgs <- &scaleset.RunnerScaleSetMessage{
				MessageID:  88,
				Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 0},
				JobCompletedMessages: []*scaleset.JobCompleted{{
					RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 42, Result: "succeeded",
				}},
			}
			return &controlledMessages{
				initial:  0,
				messages: msgs,
				delete:   func(context.Context) error { deleted.Add(1); return nil },
			}
		}
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.loop.worker.hostedDisabled = true
			p.newSession = func(context.Context) (listenerSession, error) {
				p.scaleSetID = saved.ScaleSetID
				return makeSession(), nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		router.suspend(p.loop.worker.state.Owner)
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		if deleted.Load() != 0 {
			t.Fatal("cold start acknowledged completion without durability barrier")
		}
		if err := os.Chmod(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		time.Sleep(2 * listenerRetryDelay)
		synctest.Wait()
		if deleted.Load() != 1 {
			t.Fatalf("expected completion acknowledgement after durability recovered, got %d", deleted.Load())
		}
	})
}

func TestSupervisorRetainsPendingExpiryAcrossFailedSentinelWriteAndClockCatchUp(t *testing.T) {
	t.Run("timer-two-leases", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 2)
			c.hostedDisabled = true
			first := issueLocal(t, c, 0, 2)
			second := issueLocal(t, c, 1, 2)
			for _, req := range []deviceRequest{first, second} {
				next := *c.state.Leases[req.Runner].Local
				next.Expires = time.Now().Add(localStartupLifetime + 4*time.Second)
				if err := c.assigned(req.Runner).saveLocal(&next); err != nil {
					t.Fatal(err)
				}
			}
			// Fail the first sentinel write pre-rename; both observed expiries must survive reload.
			c.save = func(*state) error { return syscall.ENOSPC }
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 2})
			p.store = store
			reloaded := make(chan struct{}, 1)
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					select {
					case reloaded <- struct{}{}:
					default:
					}
					return &controlledMessages{initial: 2}, nil
				}
				return nil
			}
			router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			defer func() {
				cancel()
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}()
			synctest.Wait()
			// Advance 5s so the old skewed Expires values are now inside [now, now+localStartupLifetime].
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			<-reloaded
			synctest.Wait()
			saved, err := store.read()
			if err != nil {
				t.Fatal(err)
			}
			for _, req := range []deviceRequest{first, second} {
				if !saved.Leases[req.Runner].Local.Expires.Equal(expiredSentinel) {
					t.Fatalf("pending expiry for %s was not retracted on reload", req.Runner)
				}
				if err := router.invokeRenewal(ctx, req, func(ctx context.Context, worker *coordinator) error {
					auth, err := worker.renewDevice(ctx, req)
					if err != nil || auth.Continue {
						return fmt.Errorf("idle runner %s regained authorization: %+v %v", req.Runner, auth, err)
					}
					return nil
				}); err != nil {
					t.Fatal(err)
				}
			}
			if err := router.invokeRenewal(ctx, first, func(ctx context.Context, worker *coordinator) error {
				w.busy = true
				auth, err := worker.renewDevice(ctx, first)
				if err != nil || !auth.Continue || !worker.state.Leases[first.Runner].Local.JobStarted {
					return fmt.Errorf("busy promotion failed after reloaded sentinel: %+v %v", auth, err)
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
		})
	})

	t.Run("renewal-before-timer", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 1)
			c.hostedDisabled = true
			req := issueLocal(t, c, 0, 1)
			next := *c.state.Leases[req.Runner].Local
			next.Expires = time.Now().Add(localStartupLifetime + 4*time.Second)
			if err := c.assigned(req.Runner).saveLocal(&next); err != nil {
				t.Fatal(err)
			}
			c.save = func(*state) error { return syscall.ENOSPC }
			// initial: 0 keeps observeStartup false so renew() observes expiry ahead of the timer.
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 0})
			p.store = store
			reloaded := make(chan struct{}, 1)
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					select {
					case reloaded <- struct{}{}:
					default:
					}
					return &controlledMessages{initial: 0}, nil
				}
				return nil
			}
			router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			defer func() {
				cancel()
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}()
			synctest.Wait()
			if err := router.invokeRenewal(ctx, req, func(ctx context.Context, worker *coordinator) error {
				_, err := worker.renewDevice(ctx, req)
				return err
			}); !isJournalWrite(err) {
				t.Fatalf("expected journal write error from renewal sentinel write, got %v", err)
			}
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			<-reloaded
			synctest.Wait()
			if saved, err := store.read(); err != nil || !saved.Leases[req.Runner].Local.Expires.Equal(expiredSentinel) {
				t.Fatalf("renewal-observed expiry was not retracted on reload: %v %+v", err, saved)
			}
			if err := router.invokeRenewal(ctx, req, func(ctx context.Context, worker *coordinator) error {
				auth, err := worker.renewDevice(ctx, req)
				if err != nil || auth.Continue {
					return fmt.Errorf("idle runner regained authorization after renewal sentinel failure: %+v %v", auth, err)
				}
				w.busy = true
				auth, err = worker.renewDevice(ctx, req)
				if err != nil || !auth.Continue || !worker.state.Leases[req.Runner].Local.JobStarted {
					return fmt.Errorf("busy promotion failed: %+v %v", auth, err)
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
		})
	})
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
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.newSession = func(ctx context.Context) (listenerSession, error) {
				select {
				case <-allowSession:
				case <-ctx.Done():
					return nil, ctx.Err()
				}
				p.scaleSetID = saved.ScaleSetID
				return &controlledMessages{initial: 1}, nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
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

func TestSupervisorReloadPreservesHostedDisableAfterFinalCleanupSyncFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 0)
		w.dispatchErr = &apiError{422}
		// Hosted rejection writes: (1) new lease, (2) dispatch intent, (3) cleanup intent, (4) final deletion.
		// Fail dir.Sync on write #4 so state.json is empty on disk before reload.
		var writes atomic.Int64
		store.syncDir = func(dir *os.File) error {
			if writes.Add(1) == 4 {
				return syscall.EIO
			}
			return dir.Sync()
		}
		p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
		p.store = store
		reloaded := make(chan struct{}, 1)
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.newSession = func(context.Context) (listenerSession, error) {
				p.scaleSetID = saved.ScaleSetID
				select {
				case reloaded <- struct{}{}:
				default:
				}
				return &controlledMessages{initial: 1}, nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
		synctest.Wait()
		if saved, err := store.read(); err != nil || writes.Load() != 4 || len(saved.Leases) != 0 {
			t.Fatalf("expected final deletion sync failure with empty journal on disk: writes=%d leases=%v err=%v", writes.Load(), saved, err)
		}
		w.dispatchErr = nil
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		<-reloaded
		synctest.Wait()
		if err := p.loop.invoke(ctx, func(context.Context) error {
			if !p.loop.worker.hostedDisabled || len(p.loop.worker.state.Leases) != 0 || w.dispatched != 1 {
				return fmt.Errorf("hosted disable lost after final cleanup sync failure: disabled=%v leases=%d dispatched=%d",
					p.loop.worker.hostedDisabled, len(p.loop.worker.state.Leases), w.dispatched)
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
		if err := store.save(c.state); err != nil {
			t.Fatal(err)
		}
		retryUntil := time.Now().Add(time.Hour)
		c.cleanupRetry = map[string]leaseRetry{
			hostedName: {until: retryUntil, delay: cleanupRetryDelay},
		}
		c.hostedRateLimitUntil = retryUntil
		p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
		p.store = store
		reloaded := make(chan struct{}, 1)
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.newSession = func(context.Context) (listenerSession, error) {
				p.scaleSetID = saved.ScaleSetID
				select {
				case reloaded <- struct{}{}:
				default:
				}
				return &controlledMessages{initial: 1}, nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		c.save = func(*state) error { return errors.New("local event write failed") }
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
		synctest.Wait()
		if err := p.loop.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: req.Runner, WorkflowRunID: 9}); err == nil {
			t.Fatal("expected journal write error")
		}
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		<-reloaded
		synctest.Wait()
		if err := p.loop.invoke(ctx, func(context.Context) error {
			if p.loop.worker.state.Leases[hostedName] == nil || !p.loop.worker.cleanupRetry[hostedName].until.Equal(retryUntil) {
				return fmt.Errorf("reload dropped cleanupRetry cooldown: lease=%v retry=%+v",
					p.loop.worker.state.Leases[hostedName], p.loop.worker.cleanupRetry[hostedName])
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		time.Sleep(time.Hour)
		synctest.Wait()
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

func TestSupervisorReloadPreservesHostedOutcomesAfterSyncFailures(t *testing.T) {
	t.Run("hosted-only-failure-final-deletion-sync", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := newFixture(t)
			hostedName := "yieldd-bootstrap-11111111-2222-4333-8444-555555555555"
			c.state.Leases = map[string]*lease{
				hostedName: {
					Name:           hostedName,
					Created:        time.Now().UTC(),
					RunnerID:       7,
					DispatchIntent: true,
					RunID:          77,
					CleanupIntent:  true,
					Conclusion:     "failure",
				},
			}
			if err := store.save(c.state); err != nil {
				t.Fatal(err)
			}
			var syncs atomic.Int64
			store.syncDir = func(dir *os.File) error {
				if syncs.Add(1) == 1 {
					return syscall.EIO
				}
				return dir.Sync()
			}
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					return &controlledMessages{initial: 1}, nil
				}
				return nil
			}
			router, err := newDeviceRouter("", []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			synctest.Wait()
			if saved, err := store.read(); err != nil || syncs.Load() != 1 || len(saved.Leases) != 0 {
				t.Fatalf("expected post-rename sync failure with empty journal on disk: syncs=%d saved=%+v err=%v", syncs.Load(), saved, err)
			}
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			select {
			case err := <-done:
				if err == nil || !strings.Contains(err.Error(), "concluded failure") {
					t.Fatalf("expected permanent hosted-only stop mentioning concluded failure, got %v", err)
				}
			default:
				cancel()
				<-done
				t.Fatal("hosted-only queue did not stop after final-deletion sync failure")
			}
			if w.dispatched != 0 || syncs.Load() < 2 {
				t.Fatalf("hosted-only queue redispatched or skipped durability barrier: dispatched=%d syncs=%d", w.dispatched, syncs.Load())
			}
		})
	})

	t.Run("hosted-only-rejected-dispatch-begin-cleanup-sync", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := newFixture(t)
			w.dispatchErr = &apiError{422}
			// Hosted-only rejected dispatch writes: (1) new lease, (2) dispatch intent, (3) cleanup intent ("rejected").
			// Fail dir.Sync on write #3 so CleanupIntent is on disk before reload.
			var writes atomic.Int64
			store.syncDir = func(dir *os.File) error {
				if writes.Add(1) == 3 {
					return syscall.EIO
				}
				return dir.Sync()
			}
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					return &controlledMessages{initial: 1}, nil
				}
				return nil
			}
			router, err := newDeviceRouter("", []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			synctest.Wait()
			if writes.Load() != 3 {
				t.Fatalf("expected sync failure on write #3 (beginCleanup), got %d", writes.Load())
			}
			w.dispatchErr = nil
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			select {
			case err := <-done:
				if err == nil || !strings.Contains(err.Error(), "bootstrap dispatch rejected") {
					t.Fatalf("expected permanent hosted-only stop after cleaning up rejected lease, got %v", err)
				}
			default:
				cancel()
				<-done
				t.Fatal("hosted-only queue did not stop after cleaning up rejected lease")
			}
			if saved, err := store.read(); err != nil || len(saved.Leases) != 0 || w.dispatched != 1 {
				t.Fatalf("rejected hosted-only queue did not clean up or redispatched: leases=%v dispatched=%d err=%v", saved, w.dispatched, err)
			}
		})
	})

	t.Run("hybrid-rejected-dispatch-pre-rename-cleanup-intent", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 0)
			w.dispatchErr = &apiError{422}
			// Fail save #3 (beginCleanup("rejected")) before rename so state.json still holds
			// only DispatchIntent=true, CleanupIntent=false, RunID=0.
			var saves atomic.Int64
			c.save = func(next *state) error {
				if saves.Add(1) == 3 {
					return syscall.ENOSPC
				}
				return store.save(next)
			}
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			reloaded := make(chan struct{}, 1)
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					select {
					case reloaded <- struct{}{}:
					default:
					}
					return &controlledMessages{initial: 1}, nil
				}
				return nil
			}
			router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			defer func() {
				cancel()
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}()
			synctest.Wait()
			savedBefore, err := store.read()
			if err != nil || saves.Load() != 3 || len(savedBefore.Leases) != 1 {
				t.Fatalf("expected pre-rename failure on write #3 leaving dispatch intent on disk: saves=%d saved=%+v err=%v", saves.Load(), savedBefore, err)
			}
			for _, l := range savedBefore.Leases {
				if !l.DispatchIntent || l.CleanupIntent || l.RunID != 0 {
					t.Fatalf("expected undispatched cleanup-less lease on disk before reload, got %+v", l)
				}
			}
			w.dispatchErr = nil
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			<-reloaded
			synctest.Wait()
			if err := p.loop.invoke(ctx, func(context.Context) error {
				worker := p.loop.worker
				if !worker.hostedDisabled || len(worker.state.Leases) != 0 || len(w.runners) != 0 || w.secret != "" || w.dispatched != 1 {
					return fmt.Errorf("rejected dispatch did not clean up or disable hosted after pre-rename reload: disabled=%v leases=%d runners=%d secret=%q dispatched=%d",
						worker.hostedDisabled, len(worker.state.Leases), len(w.runners), w.secret, w.dispatched)
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
			// Verify local Mac provisioning continues normally on the recovered hybrid queue.
			if offer := router.queue.pollNow(0); offer != nil {
				t.Fatalf("unexpected pre-existing offer on slot 0: %+v", offer)
			}
			synctest.Wait()
			offer := router.queue.pollNow(0)
			if offer == nil {
				t.Fatal("hybrid queue did not offer local work after recovering rejected hosted dispatch")
			}
			req := requestFor(offer)
			if err := router.invoke(ctx, req, func(ctx context.Context, worker *coordinator) error {
				_, err := worker.acceptDevice(ctx, req)
				return err
			}); err != nil {
				t.Fatalf("local acceptance failed after hosted rejection recovery: %v", err)
			}
			if err := p.loop.invoke(ctx, func(context.Context) error {
				if len(w.runners) != 1 || w.dispatched != 1 {
					return fmt.Errorf("expected 1 local runner and 1 total hosted dispatch attempt: runners=%d dispatched=%d", len(w.runners), w.dispatched)
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
		})
	})

	t.Run("hosted-only-rejected-dispatch-pre-rename-cleanup-intent", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := newFixture(t)
			w.dispatchErr = &apiError{422}
			var saves atomic.Int64
			c.save = func(next *state) error {
				if saves.Add(1) == 3 {
					return syscall.ENOSPC
				}
				return store.save(next)
			}
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					return &controlledMessages{initial: 1}, nil
				}
				return nil
			}
			router, err := newDeviceRouter("", []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			synctest.Wait()
			if saves.Load() != 3 {
				t.Fatalf("expected pre-rename failure on write #3, got %d", saves.Load())
			}
			w.dispatchErr = nil
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			select {
			case err := <-done:
				if err == nil || !strings.Contains(err.Error(), "bootstrap dispatch rejected") {
					t.Fatalf("expected permanent hosted-only stop after cleaning up pre-rename rejected lease, got %v", err)
				}
			default:
				cancel()
				<-done
				t.Fatal("hosted-only queue did not stop after cleaning up pre-rename rejected lease")
			}
			if saved, err := store.read(); err != nil || len(saved.Leases) != 0 || w.runner != nil || w.secret != "" || w.dispatched != 1 {
				t.Fatalf("pre-rename rejected hosted-only queue left artifacts or redispatched: leases=%v runner=%v secret=%q dispatched=%d err=%v",
					saved, w.runner, w.secret, w.dispatched, err)
			}
		})
	})

	t.Run("hybrid-rate-limited-final-deletion-sync", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			c, w, store := concurrentFixture(t, 0)
			w.dispatchErr = &rateLimitError{apiError: &apiError{429}, retryAt: time.Now().Add(time.Second)}
			var writes atomic.Int64
			store.syncDir = func(dir *os.File) error {
				if writes.Add(1) == 4 {
					return syscall.EIO
				}
				return dir.Sync()
			}
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1})
			p.store = store
			reloaded := make(chan struct{}, 1)
			p.initialize = func(ctx context.Context, saved *state) error {
				if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
					return err
				}
				p.loop.worker.runners, p.loop.worker.bootstrap = w, w
				p.newSession = func(context.Context) (listenerSession, error) {
					p.scaleSetID = saved.ScaleSetID
					select {
					case reloaded <- struct{}{}:
					default:
					}
					return &controlledMessages{initial: 1}, nil
				}
				return nil
			}
			router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- p.supervise(ctx, router) }()
			defer func() {
				cancel()
				if err := <-done; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}()
			synctest.Wait()
			if writes.Load() != 4 {
				t.Fatalf("expected final deletion sync failure on write #4, got %d", writes.Load())
			}
			w.dispatchErr = nil
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			<-reloaded
			synctest.Wait()
			if err := p.loop.invoke(ctx, func(context.Context) error {
				worker := p.loop.worker
				if worker.hostedBackoffDelay < time.Minute || !worker.hostedBackoffActive() || w.dispatched != 1 {
					return fmt.Errorf("rate-limited cooldown lost after final deletion sync failure: delay=%v active=%v dispatched=%d",
						worker.hostedBackoffDelay, worker.hostedBackoffActive(), w.dispatched)
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
		})
	})

	t.Run("hybrid-failure-post-rename-vs-pre-rename-backoff", func(t *testing.T) {
		for _, preRename := range []bool{false, true} {
			name := "post-rename-sync"
			if preRename {
				name = "pre-rename-save"
			}
			t.Run(name, func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					ctx, cancel := context.WithCancel(t.Context())
					defer cancel()
					c, w, store := concurrentFixture(t, 0)
					hostedName := "yieldd-bootstrap-22222222-3333-4444-8555-666666666666"
					c.state.Leases = map[string]*lease{
						hostedName: {
							Name:           hostedName,
							Created:        time.Now().UTC(),
							RunnerID:       8,
							DispatchIntent: true,
							RunID:          88,
							CleanupIntent:  true,
							Conclusion:     "failure",
						},
					}
					if err := store.save(c.state); err != nil {
						t.Fatal(err)
					}
					if preRename {
						c.save = func(*state) error { return syscall.ENOSPC }
					} else {
						var syncs atomic.Int64
						store.syncDir = func(dir *os.File) error {
							if syncs.Add(1) == 1 {
								return syscall.EIO
							}
							return dir.Sync()
						}
					}
					p := testPlatform(t, ctx, c, &controlledMessages{initial: 0})
					p.store = store
					reloaded := make(chan struct{}, 1)
					p.initialize = func(ctx context.Context, saved *state) error {
						if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
							return err
						}
						p.loop.worker.runners, p.loop.worker.bootstrap = w, w
						p.newSession = func(context.Context) (listenerSession, error) {
							p.scaleSetID = saved.ScaleSetID
							select {
							case reloaded <- struct{}{}:
							default:
							}
							return &controlledMessages{initial: 0}, nil
						}
						return nil
					}
					router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
					if err != nil {
						t.Fatal(err)
					}
					done := make(chan error, 1)
					go func() { done <- p.supervise(ctx, router) }()
					defer func() {
						cancel()
						if err := <-done; err != nil && !onlyCancellation(err) {
							t.Error(err)
						}
					}()
					synctest.Wait()
					time.Sleep(listenerRetryDelay)
					synctest.Wait()
					<-reloaded
					synctest.Wait()
					if err := p.loop.invoke(ctx, func(context.Context) error {
						worker := p.loop.worker
						if worker.hostedBackoffDelay != cleanupRetryDelay || !worker.hostedBackoffActive() || worker.lastHostedFailure.IsZero() || len(worker.state.Leases) != 0 {
							return fmt.Errorf("unexpected hybrid failure backoff after reload: delay=%v active=%v lastFailure=%v leases=%d",
								worker.hostedBackoffDelay, worker.hostedBackoffActive(), worker.lastHostedFailure, len(worker.state.Leases))
						}
						return nil
					}); err != nil {
						t.Fatal(err)
					}
				})
			})
		}
	})
}

func TestRunHidesStaleOffersWhileSessionCloseBlocks(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 2)
		issued := issueLocal(t, c, 0, 2)
		if err := c.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: 1, RunnerName: issued.Runner, WorkflowRunID: 9}); err != nil {
			t.Fatal(err)
		}
		offerLease := &lease{
			Name:    "yieldd-bootstrap-33333333-4444-4555-8666-777777777777",
			Created: time.Now().UTC(),
			Local:   &localLease{DeviceID: testDevice, Slot: 1, Phase: localOffered, Expires: time.Now().UTC().Add(offerLifetime)},
		}
		c.state.Leases[offerLease.Name] = offerLease
		if err := store.save(c.state); err != nil {
			t.Fatal(err)
		}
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
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		if offer := router.queue.pollNow(1); offer == nil || offer.Runner != offerLease.Name {
			t.Fatalf("expected active offer on slot 1 before failure, got %+v", offer)
		}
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
		_ = w
	})
}

func TestColdStartupFreshUnwritableQueueSuspendsWithoutBlockingSibling(t *testing.T) {
	badDir := filepath.Join(t.TempDir(), "bad-queue")
	goodDir := filepath.Join(t.TempDir(), "good-queue")
	if err := os.MkdirAll(badDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(goodDir, 0o700); err != nil {
		t.Fatal(err)
	}
	// Pre-create coordinator.lock with no state.json, then make the directory read-only.
	lockPath := filepath.Join(badDir, "coordinator.lock")
	if err := os.WriteFile(lockPath, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(badDir, 0o500); err != nil {
		t.Fatal(err)
	}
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

		badReady := make(chan struct{}, 1)
		goodReady := make(chan struct{}, 1)
		badWorld := &fakeWorld{}
		goodWorld := &fakeWorld{}
		bad.initialize = func(ctx context.Context, saved *state) error {
			if err := bad.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			bad.loop.worker.runners, bad.loop.worker.bootstrap = badWorld, badWorld
			bad.newSession = func(context.Context) (listenerSession, error) {
				bad.scaleSetID = 11
				select {
				case badReady <- struct{}{}:
				default:
				}
				return &controlledMessages{initial: 0}, nil
			}
			return nil
		}
		good.loop.worker.runners, good.loop.worker.bootstrap = goodWorld, goodWorld
		good.newSession = func(context.Context) (listenerSession, error) {
			good.scaleSetID = 12
			select {
			case goodReady <- struct{}{}:
			default:
			}
			return &controlledMessages{initial: 0}, nil
		}

		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{bad.loop, good.loop})
		if err != nil {
			t.Fatal(err)
		}
		router.suspend(initialOwner)

		badDone := make(chan error, 1)
		goodDone := make(chan error, 1)
		go func() { badDone <- bad.supervise(ctx, router) }()
		go func() { goodDone <- good.supervise(ctx, router) }()
		defer func() {
			cancel()
			for _, ch := range []chan error{badDone, goodDone} {
				if err := <-ch; err != nil && !onlyCancellation(err) {
					t.Error(err)
				}
			}
		}()

		synctest.Wait()
		select {
		case <-goodReady:
		default:
			t.Fatal("healthy sibling did not start serving while fresh bad queue was suspended")
		}
		select {
		case <-badReady:
			t.Fatal("suspended fresh queue opened a session before write access was restored")
		default:
		}

		if err := os.Chmod(badDir, 0o700); err != nil {
			t.Fatal(err)
		}
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		select {
		case <-badReady:
		default:
			t.Fatal("fresh queue did not join after write access was restored")
		}
		saved, err := bad.store.read()
		if err != nil {
			t.Fatalf("expected persisted state.json after reload, got %v", err)
		}
		if saved.Owner != initialOwner || !saved.Config.sameRoute(badCfg) {
			t.Fatalf("persisted journal changed owner or route: got owner=%q cfg=%+v want owner=%q", saved.Owner, saved.Config, initialOwner)
		}
	})
}

type blockingRunnerLookup struct {
	*concurrentWorld
	started chan struct{}
}

func (b *blockingRunnerLookup) GetRunnerByName(ctx context.Context, _ string) (*scaleset.RunnerReference, error) {
	select {
	case b.started <- struct{}{}:
	default:
	}
	<-ctx.Done()
	return nil, ctx.Err()
}

func TestStaleLocalProbeTimeoutDoesNotStarveSiblingRenewal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, _ := concurrentFixture(t, 2)
		c.hostedDisabled = true
		stale := issueLocal(t, c, 0, 2)
		healthy := issueLocal(t, c, 1, 2)
		for i, req := range []deviceRequest{stale, healthy} {
			if err := c.HandleJobStarted(ctx, &scaleset.JobStarted{RunnerID: i + 1, RunnerName: req.Runner, WorkflowRunID: int64(10 + i)}); err != nil {
				t.Fatal(err)
			}
		}
		// Make slot 0 stale so the placement turn invokes probeStaleLocal.
		c.localProbeAfter[stale.Runner] = time.Now().Add(-time.Second)
		blocker := &blockingRunnerLookup{concurrentWorld: w, started: make(chan struct{}, 1)}
		c.runners = blocker
		w.busy = true
		loop := newCoordinatorLoop(ctx, c)
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
		if err != nil {
			t.Fatal(err)
		}
		loopDone := make(chan error, 1)
		go func() { loopDone <- loop.run() }()
		defer func() {
			cancel()
			<-loopDone
		}()

		placementDone := make(chan error, 1)
		go func() {
			_, err := loop.HandleDesiredRunnerCount(ctx, 2)
			placementDone <- err
		}()
		<-blocker.started

		renewStart := time.Now()
		renewDone := make(chan error, 1)
		go func() {
			renewDone <- router.invokeRenewal(ctx, healthy, func(ctx context.Context, worker *coordinator) error {
				auth, err := worker.renewDevice(ctx, healthy)
				if err != nil || !auth.Continue {
					return fmt.Errorf("sibling renewal rejected: %+v %v", auth, err)
				}
				return nil
			})
		}()
		if err := <-renewDone; err != nil {
			t.Fatal(err)
		}
		elapsed := time.Since(renewStart)
		if elapsed >= 30*time.Second {
			t.Fatalf("stalled probe starved sibling renewal for %v (want < 30s)", elapsed)
		}
		if err := <-placementDone; err != nil {
			t.Fatal(err)
		}
	})
}

func TestStartupExpiryBatchesSimultaneousLeasesIntoOneSave(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 2)
		c.hostedDisabled = true
		first := issueLocal(t, c, 0, 2)
		second := issueLocal(t, c, 1, 2)
		for _, req := range []deviceRequest{first, second} {
			next := *c.state.Leases[req.Runner].Local
			next.Expires = time.Now().Add(-time.Second)
			if err := c.assigned(req.Runner).saveLocal(&next); err != nil {
				t.Fatal(err)
			}
		}
		var saves atomic.Int64
		c.save = func(next *state) error {
			saves.Add(1)
			return store.save(next)
		}
		loop := newCoordinatorLoop(ctx, c)
		if _, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop}); err != nil {
			t.Fatal(err)
		}
		loopDone := make(chan error, 1)
		go func() { loopDone <- loop.run() }()
		defer func() {
			cancel()
			<-loopDone
		}()
		if _, err := loop.HandleDesiredRunnerCount(ctx, 2); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if err := loop.invoke(ctx, func(context.Context) error {
			for _, req := range []deviceRequest{first, second} {
				if !c.state.Leases[req.Runner].Local.Expires.Equal(expiredSentinel) {
					return fmt.Errorf("lease %s was not retracted", req.Runner)
				}
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		if saves.Load() != 1 {
			t.Fatalf("expected 1 batched journal save for two simultaneous expiries, got %d", saves.Load())
		}
		_ = w
	})
}

func TestSupervisorRetainsPendingExpiryAcrossSurplusRetractionFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		c, w, store := concurrentFixture(t, 1)
		c.hostedDisabled = true
		req := issueLocal(t, c, 0, 1)
		// Unexpired idle lease: zero demand marks it surplus and retracts it via retractExpiredLocal.
		c.save = func(*state) error { return syscall.ENOSPC }
		p := testPlatform(t, ctx, c, &controlledMessages{initial: 0})
		p.store = store
		reloaded := make(chan struct{}, 1)
		p.initialize = func(ctx context.Context, saved *state) error {
			if err := p.initializeLoop(ctx, saved, "test-token", false, 1); err != nil {
				return err
			}
			p.loop.worker.runners, p.loop.worker.bootstrap = w, w
			p.newSession = func(context.Context) (listenerSession, error) {
				p.scaleSetID = saved.ScaleSetID
				select {
				case reloaded <- struct{}{}:
				default:
				}
				// Even if demand returns to 1 on reload, the pending surplus retraction must hold.
				return &controlledMessages{initial: 1}, nil
			}
			return nil
		}
		router, err := newDeviceRouter(testDevice, []*coordinatorLoop{p.loop})
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- p.supervise(ctx, router) }()
		defer func() {
			cancel()
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}()
		synctest.Wait()
		time.Sleep(listenerRetryDelay)
		synctest.Wait()
		<-reloaded
		synctest.Wait()
		if saved, err := store.read(); err != nil || !saved.Leases[req.Runner].Local.Expires.Equal(expiredSentinel) {
			t.Fatalf("surplus-retracted lease did not preserve observedExpired across reload: err=%v lease=%+v", err, saved.Leases[req.Runner])
		}
		if err := router.invokeRenewal(ctx, req, func(ctx context.Context, worker *coordinator) error {
			auth, err := worker.renewDevice(ctx, req)
			if err != nil || auth.Continue {
				return fmt.Errorf("surplus-retracted idle lease regained authorization: %+v %v", auth, err)
			}
			return nil
		}); err != nil {
			t.Fatal(err)
		}
	})
}
