package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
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
		read(issued, "renew", 503)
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
