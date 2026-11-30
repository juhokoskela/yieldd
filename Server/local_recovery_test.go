package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

type cleanupTimeout struct{ bootstrapAPI }

func (cleanupTimeout) runnerBusy(context.Context, string, int) (bool, error) {
	return false, context.DeadlineExceeded
}

func TestLocalCompletionFailureRetriesWithoutMacRestart(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _, request := localFixture(t)
		if _, err := c.acceptDevice(t.Context(), request); err != nil {
			t.Fatal(err)
		}
		c.bootstrap = cleanupTimeout{w}
		if err := c.completeDevice(t.Context(), request); err == nil {
			t.Fatal("expected timeout")
		}
		if !singleLease(c.state).CleanupIntent {
			t.Fatal("lost cleanup intent")
		}
		w.assignedJobs = 0
		if n, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 1 {
			t.Fatal(n, err)
		}
		c.bootstrap = w
		time.Sleep(cleanupRetryDelay)
		if n, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 0 {
			t.Fatal(n, err)
		}
		w.assignedJobs = 1
		if n, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 1 || w.dispatched != 1 {
			t.Fatal(n, err)
		}
	})
}

func TestCompletedAssignmentRefreshesCachedDemandBeforeClaimingCapacity(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	if err := c.completeDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	w.assignedJobs = 0
	c.device.pollNow(0)
	for range 3 {
		if n, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 0 || singleLease(c.state) != nil {
			t.Fatal("cached count reclaimed capacity", n, err)
		}
	}
	if w.demandCalls != 3 || c.device.slots[0].owner != "" {
		t.Fatal("did not recheck cached demand", w.demandCalls, c.device.slots[0].owner)
	}
	w.demandErr = context.DeadlineExceeded
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || c.demandRetryAt.IsZero() || c.device.slots[0].owner != "" {
		t.Fatal("failed refresh consumed capacity", err)
	}
	c.demandRetryAt = time.Now()
	w.demandErr, w.assignedJobs = nil, 1
	if n, err := c.HandleDesiredRunnerCount(t.Context(), 1); err != nil || n != 1 || singleLease(c.state).Local == nil {
		t.Fatal("fresh demand did not create an offer", n, err)
	}
}

func TestZeroDemandRevokesIdleStartupButRetainsIssuedCapacity(t *testing.T) {
	c, w, store, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	if n, err := c.HandleDesiredRunnerCount(t.Context(), 0); err != nil || n != 1 {
		t.Fatal(n, err)
	}
	saved, err := store.load(c.state.Config)
	if err != nil || singleLease(saved) == nil || !singleLease(saved).Local.expired() || c.device.slots[0].owner != c.state.Owner {
		t.Fatal("startup retraction lost the issued reservation", saved, err)
	}
	if authorization, err := c.renewDevice(t.Context(), request); err != nil || authorization.Continue {
		t.Fatal("idle runner retained startup authorization", authorization, err)
	}
	w.busy = true
	if authorization, err := c.renewDevice(t.Context(), request); err != nil || !authorization.Continue {
		t.Fatal("a running job was interrupted by a zero count", authorization, err)
	}
	if err := c.completeDevice(t.Context(), request); err != nil || c.device.slots[0].owner != c.state.Owner || w.runner == nil {
		t.Fatal("busy completion released capacity or removed active runner", err)
	}
	w.busy = false
	if err := c.completeDevice(t.Context(), request); err != nil || c.device.slots[0].owner == "" {
		t.Fatal("replayed acknowledgement bypassed pending cleanup retry", err)
	}
	c.cleanupRetry[request.Runner] = leaseRetry{until: time.Now()}
	if err := c.completeDevice(t.Context(), request); err != nil || c.device.slots[0].owner != "" {
		t.Fatal("confirmed destruction did not release capacity", err)
	}
}

func TestAcceptedLocalLeaseCleansUpOnExpiryOrZeroDemand(t *testing.T) {
	for _, expired := range []bool{false, true} {
		t.Run(map[bool]string{false: "zero-demand", true: "expired"}[expired], func(t *testing.T) {
			c, w, _, request := localFixture(t)
			w.generateErr = context.DeadlineExceeded
			if _, err := c.acceptDevice(t.Context(), request); err == nil {
				t.Fatal("expected registration failure")
			}
			demand := 0
			if expired {
				singleLease(c.state).Local.Expires = time.Now().Add(-time.Hour)
				demand = 1
			}
			if n, err := c.HandleDesiredRunnerCount(t.Context(), demand); err != nil || n != 0 || singleLease(c.state) != nil {
				t.Fatal(n, err)
			}
			if w.runner != nil {
				t.Fatal("registration retained")
			}
		})
	}
}

func TestFailedLocalSaveDoesNotCommitPhaseInMemory(t *testing.T) {
	for _, phase := range []localPhase{localAccepted, localIssued} {
		t.Run(string(phase), func(t *testing.T) {
			c, _, store, request := localFixture(t)
			failure := errors.New("disk failure")
			c.save = func(s *state) error {
				if singleLease(s).Local.Phase == phase {
					return failure
				}
				return store.save(s)
			}
			if _, err := c.acceptDevice(t.Context(), request); !errors.Is(err, failure) {
				t.Fatal(err)
			}
			disk, err := store.load(c.state.Config)
			if err != nil {
				t.Fatal(err)
			}
			if singleLease(c.state).Local.Phase == phase || singleLease(c.state).Local.Phase != singleLease(disk).Local.Phase {
				t.Fatal("phase advanced before durable save")
			}
		})
	}
}

func TestExpiredOfferFailedSaveRetainsLocalIdentity(t *testing.T) {
	c, w, _, _ := localFixture(t)
	singleLease(c.state).Local.Expires = time.Now().Add(-time.Hour)
	failure := errors.New("disk failure")
	c.save = func(*state) error { return failure }
	if _, err := c.HandleDesiredRunnerCount(t.Context(), 1); !errors.Is(err, failure) {
		t.Fatal(err)
	}
	if singleLease(c.state).Local == nil || len(w.events) != 0 {
		t.Fatal("failed publication advanced provisioning")
	}
}

func TestIssuedLocalHoldIsReportedOnceAndNeverExpires(t *testing.T) {
	c, w, _, request := localFixture(t)
	if _, err := c.acceptDevice(t.Context(), request); err != nil {
		t.Fatal(err)
	}
	w.assignedJobs = 0
	var logs bytes.Buffer
	c.logger = slog.New(slog.NewTextHandler(&logs, nil))
	singleLease(c.state).Local.Expires = time.Now().Add(-time.Hour)
	for _, demand := range []int{0, 1, 0} {
		if n, err := c.HandleDesiredRunnerCount(t.Context(), demand); err != nil || n != 1 {
			t.Fatal(n, err)
		}
	}
	if bytes.Count(logs.Bytes(), []byte("retains its slot")) != 1 {
		t.Fatal(logs.String())
	}
	if _, err := c.reconcile(t.Context(), true); err == nil {
		t.Fatal("issued lease bypassed")
	}
}

func TestTransientCleanupClassificationPreservesOtherFailures(t *testing.T) {
	disk := errors.New("disk failure")
	for _, test := range []struct {
		err   error
		retry bool
	}{
		{context.DeadlineExceeded, true}, {&apiError{503}, true}, {&apiError{403}, false},
		{context.Canceled, false}, {errors.Join(context.DeadlineExceeded, disk), false},
		{fmt.Errorf("outer: %w", errors.Join(context.DeadlineExceeded, disk)), false}, {runnerStillBusy, true},
	} {
		if transientFailure(test.err) != test.retry {
			t.Fatal(test.err)
		}
	}
}

func TestAcceptedExpiryRechecksDemandWithoutAnotherCallback(t *testing.T) {
	for _, tc := range []struct {
		name               string
		live               int
		readErr            error
		blocked, localOnly bool
		wantDispatch       int
	}{
		{name: "no work"},
		{name: "work remains", live: 1, wantDispatch: 1},
		{name: "read unavailable", readErr: context.DeadlineExceeded},
		{name: "hosted blocked", live: 1, blocked: true},
		{name: "local only with idle slot", localOnly: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _, req := localFixture(t)
				w.generateErr = context.DeadlineExceeded
				if _, err := c.acceptDevice(t.Context(), req); err == nil {
					t.Fatal("expected interrupted acceptance")
				}
				w.generateErr = nil
				c.hostedDisabled = tc.blocked
				if tc.localOnly {
					c.state.Config.LocalOnly = true
					c.state.Config.Fallback = ""
				}
				ctx, cancel := context.WithCancel(t.Context())
				loop := newCoordinatorLoop(ctx, c)
				router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
				if err != nil {
					cancel()
					t.Fatal(err)
				}
				startLoops(t, cancel, []*coordinatorLoop{loop})
				if tc.localOnly {
					router.queue.setPolling(0, true)
				}
				w.assignedJobs, w.demandErr = tc.live, tc.readErr
				if _, err := loop.HandleDesiredRunnerCount(ctx, 1); err != nil {
					t.Fatal(err)
				}
				time.Sleep(registrationLifetime)
				synctest.Wait()
				if c.state.Leases[req.Runner] != nil || w.dispatched != tc.wantDispatch || w.demandCalls == 0 {
					t.Fatalf("leases=%v dispatches=%d reads=%d", c.state.Leases, w.dispatched, w.demandCalls)
				}
				if tc.localOnly && len(c.state.Leases) != 0 {
					t.Fatal("local offer placed on stale demand")
				}
				if tc.blocked && !slices.Contains(router.queue.waiting, c.state.Owner) {
					t.Fatal("owner missing from capacity queue")
				}
				if tc.readErr != nil && c.demandRetryAt.IsZero() {
					t.Fatal("retry was not armed")
				}
			})
		})
	}
}

func TestStrandedStartedLeaseRequiresConfirmedAbsence(t *testing.T) {
	for _, result := range []string{"absent", "present", "lookup failure"} {
		t.Run(result, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store := concurrentFixture(t, 1)
				req := issueLocal(t, c, 0, 1)
				id := c.state.Leases[req.Runner].RunnerID
				if err := c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: req.Runner, RunnerID: id}); err != nil {
					t.Fatal(err)
				}
				// A cache-hit renewal extends the grace window.
				time.Sleep(time.Minute)
				if auth, err := c.renewDevice(t.Context(), req); err != nil || !auth.Continue {
					t.Fatal(auth, err)
				}
				if result != "present" {
					delete(w.runners, req.Runner)
				}
				if result == "lookup failure" {
					w.lookupErr = errors.New("offline")
				}
				time.Sleep(localContactGrace - time.Minute)
				requireDemand(t, c, 1)
				if c.state.Leases[req.Runner].Local.Fenced {
					t.Fatal("renewal did not extend grace")
				}
				time.Sleep(time.Minute + time.Second)
				requireDemand(t, c, 1)
				saved, err := store.read()
				if err != nil {
					t.Fatal(err)
				}
				want := result == "absent"
				if saved.Leases[req.Runner].Local.Fenced != want || (w.dispatched == 1) != want || c.device.slots[0].runner != req.Runner {
					t.Fatal("unexpected stale reconciliation", saved.Leases[req.Runner], w.dispatched)
				}
				if !want {
					return
				}
				if w.demandCalls == 0 {
					t.Fatal("placed overflow without a live read")
				}
				if auth, err := c.renewDevice(t.Context(), req); err != nil || auth.Continue {
					t.Fatal("fenced renewal", auth, err)
				}
				if err := c.HandleJobCompleted(t.Context(), &scaleset.JobCompleted{RunnerName: req.Runner, RunnerID: id, Result: "succeeded"}); err != nil {
					t.Fatal(err)
				}
				saved, err = store.read()
				if err != nil || !saved.Leases[req.Runner].Local.JobSucceeded || !saved.Leases[req.Runner].Local.JobCompleted {
					t.Fatal("late result lost", err)
				}
				if err := c.completeDevice(t.Context(), req); err != nil || c.device.slots[0].owner != "" {
					t.Fatal("completion retained fenced slot", err)
				}
			})
		})
	}
}

func TestExpiredStartupRemainsRetractedOnReload(t *testing.T) {
	for _, cause := range []string{"surplus", "renew"} {
		t.Run(cause, func(t *testing.T) {
			c, w, store, req := localFixture(t)
			if _, err := c.acceptDevice(t.Context(), req); err != nil {
				t.Fatal(err)
			}
			// A backward clock step puts the original absolute expiry beyond its lifetime.
			if cause == "renew" {
				c.state.Leases[req.Runner].Local.Expires = time.Now().Add(2 * localStartupLifetime)
			}
			writes := 0
			c.save = func(s *state) error { writes++; return store.save(s) }
			for range 2 {
				if cause == "surplus" {
					requireDemand(t, c, 0)
				} else if auth, err := c.renewDevice(t.Context(), req); err != nil || auth.Continue {
					t.Fatal(auth, err)
				}
			}
			saved, err := store.read()
			if err != nil || !saved.Leases[req.Runner].Local.Expires.Equal(expiredSentinel) || writes != 1 {
				t.Fatal("expiry was not durably retracted exactly once", writes, err)
			}
			c.state = saved
			w.busy = true
			if auth, err := c.renewDevice(t.Context(), req); err != nil || !auth.Continue || !c.state.Leases[req.Runner].Local.JobStarted {
				t.Fatal("busy promotion", auth, err)
			}
		})
	}
}

func TestAcceptedLocalKeepsQueueServingAfterCleanupFailure(t *testing.T) {
	c, w, _, req := localFixture(t)
	w.generateErr = context.DeadlineExceeded
	if _, err := c.acceptDevice(t.Context(), req); err == nil {
		t.Fatal("expected interrupted registration")
	}
	w.generateErr = nil
	c.state.Leases[req.Runner].Local.Expires = expiredSentinel
	w.runner = &scaleset.RunnerReference{ID: 7, Name: req.Runner, RunnerScaleSetID: c.state.ScaleSetID + 1}
	requireDemand(t, c, 1)
	if c.paused == nil || !strings.Contains(c.paused.Error(), "identity does not match") || len(c.state.Leases) != 1 || c.state.Leases[req.Runner].Local.Phase != localAccepted || c.device.slots[0].runner != req.Runner {
		t.Fatalf("accepted reservation did not survive permanent cleanup failure: paused=%v leases=%d", c.paused, len(c.state.Leases))
	}
}
