package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestLocalLifecycleAndFailureRecovery(t *testing.T) {
	t.Run("offer_issued_expired_retracted_and_busy_cleanup", func(t *testing.T) {
		c, w, store, req := localFixture(t)
		must(t, len(w.events) == 0 && singleLease(c.state).Local.Phase == localOffered, "offer provisioned externally")
		checkJournalOmitsCredential(t, c, store)
		w.beforeGenerate = func() {
			must(t, singleLease(mustLoad(t, store, c.state.Config)).Local.Phase == localAccepted, "acceptance not durable")
		}
		must(t, mustAccept(t, c, req).JIT == "private-jit" && singleLease(mustLoad(t, store, c.state.Config)).Local.Phase == localIssued, "delivery not durable")
		_, err := c.acceptDevice(t.Context(), req)
		must(t, err != nil && w.dispatched == 0 && w.secret == "", "replayed credentials")

		c2, w2, store2, req2 := localFixture(t)
		mustAccept(t, c2, req2)
		c2.state = mustLoad(t, store2, c2.state.Config)
		c2.device.slots[0].availableUntil, w2.assignedJobs = time.Time{}, 0
		expireLocal(c2, req2.Runner, time.Hour)
		for _, demand := range []int{0, 1} {
			must(t, mustDemand(t, c2, demand) == 1, "lost local capacity")
		}
		_, err = c2.reconcile(t.Context(), true)
		must(t, err != nil && w2.dispatched == 0 && w2.runner != nil, "replaced local execution")
		mustComplete(t, c2, req2)
		must(t, singleLease(c2.state) == nil && w2.runner == nil, "local completion did not clean up")
		mustComplete(t, c2, req2)

		c3, w3, _, req3 := localFixture(t)
		expireLocal(c3, req3.Runner, time.Second)
		_, err = c3.acceptDevice(t.Context(), req3)
		must(t, err != nil, "expired offer accepted")
		mustDemand(t, c3, 1)
		must(t, w3.dispatched == 1 && singleLease(c3.state).Local == nil, "no hosted fallback")
		mustComplete(t, c3, req3)
		must(t, singleLease(c3.state) != nil && w3.runner != nil, "late local ack deleted hosted execution")

		c4, w4, _, _ := localFixture(t)
		must(t, mustDemand(t, c4, 0) == 0, "did not retract")
		c4.device.slots[0].availableUntil = time.Now().Add(-time.Second)
		mustDemand(t, c4, 1)
		must(t, w4.dispatched == 1, "offline Mac prevented fallback")

		c5, w5, store5, req5 := localFixture(t)
		mustAccept(t, c5, req5)
		w5.busy = true
		mustComplete(t, c5, req5)
		saved := mustLoad(t, store5, c5.state.Config)
		must(t, singleLease(saved).CleanupIntent && w5.runner != nil, "cleanup intent lost or busy runner removed")
		c5.state, c5.cleanupRetry, w5.busy = saved, nil, false
		mustComplete(t, c5, req5)
		must(t, singleLease(c5.state) == nil && w5.runner == nil, "idle registration not cleaned up")
	})

	for _, phase := range []localPhase{localAccepted, localIssued} {
		t.Run("failure_before_delivery/"+string(phase), func(t *testing.T) {
			c, w, store, req := localFixture(t)
			c.save = func(s *state) error {
				if singleLease(s) != nil && singleLease(s).Local.Phase == phase {
					return errors.New("disk failure")
				}
				return store.save(s)
			}
			v, err := c.acceptDevice(t.Context(), req)
			must(t, err != nil && v == nil, "returned credentials after failed save")
			c.save, c.state = store.save, mustLoad(t, store, c.state.Config)
			mustComplete(t, c, req)
			must(t, w.runner == nil && singleLease(c.state) == nil, "failed acceptance not cleaned up")
		})
	}

	for _, field := range []string{"device", "owner", "runner"} {
		t.Run("identity_bound/"+field, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			switch field {
			case "device":
				req.DeviceID = "other"
			case "owner":
				req.Owner = "other"
			case "runner":
				req.Runner = "../other"
			}
			_, err := c.acceptDevice(t.Context(), req)
			must(t, err != nil && c.completeDevice(t.Context(), req) != nil && len(w.events) == 0, "invalid identity acted")
		})
	}

	for _, invalid := range []string{"device", "phase", "run", "issued", "accepted-id"} {
		t.Run("reject_mixed_state/"+invalid, func(t *testing.T) {
			c, _, store, _ := localFixture(t)
			l := singleLease(c.state)
			switch invalid {
			case "device":
				l.Local.DeviceID = "another-device"
			case "phase":
				l.Local.Phase = "unknown"
			case "run":
				l.RunnerID, l.DispatchIntent, l.RunID = 7, true, 99
			case "issued":
				l.Local.Phase = localIssued
			case "accepted-id":
				l.Local.Phase, l.RunnerID = localAccepted, 7
			}
			noErr(t, store.save(c.state))
			_, err := store.load(c.state.Config)
			must(t, err != nil, "invalid local state accepted")
		})
	}
}

func TestDeviceHTTPListenerAndLoopSafety(t *testing.T) {
	t.Run("auth_replay_binding_and_input_validation", func(t *testing.T) {
		c, _, _, req := localFixture(t)
		loop, _ := startLoop(t, c)
		server := httptest.NewServer(deviceHandlerFor(t, loop, testToken))
		t.Cleanup(server.Close)
		body, _ := json.Marshal(req)
		for _, tc := range []struct {
			path, token string
			status      int
		}{
			{"accept", "wrong", 401}, {"renew", "wrong", 401}, {"poll", testToken, 200}, {"accept", testToken, 200},
			{"renew", testToken, 200}, {"accept", testToken, 410}, {"complete", testToken, 200}, {"complete", testToken, 200},
		} {
			r, _ := http.NewRequestWithContext(t.Context(), "POST", server.URL+"/v1/"+tc.path, strings.NewReader(string(body)))
			r.Header.Set("Authorization", "Bearer "+tc.token)
			resp, err := http.DefaultClient.Do(r)
			noErr(t, err)
			data, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			mustf(t, resp.StatusCode == tc.status && (tc.status == 200 || !strings.Contains(string(data), "private-jit")), "%s: %d %s", tc.path, resp.StatusCode, data)
		}

		for _, addr := range []string{"0.0.0.0:0", "[::]:0"} {
			l, err := listenForDevice(addr, testToken, false)
			if err == nil {
				l.Close()
			}
			must(t, err != nil && strings.Contains(err.Error(), "--allow-non-loopback-client-listen"), addr, err)
		}
		for _, addr := range []string{":0", "localhost:0", "192.168.1.2:0"} {
			for _, allow := range []bool{false, true} {
				l, err := listenForDevice(addr, testToken, allow)
				if err == nil {
					l.Close()
				}
				must(t, err != nil, addr, allow)
			}
		}
		for _, tc := range []struct {
			addr  string
			allow bool
		}{{"127.0.0.1:0", false}, {"[::1]:0", false}, {"127.0.0.1:0", true}, {"0.0.0.0:0", true}, {"[::]:0", true}} {
			l, err := listenForDevice(tc.addr, testToken, tc.allow)
			noErr(t, err)
			l.Close()
			l2, err := listenForDevice(tc.addr, "short", tc.allow)
			if err == nil {
				l2.Close()
			}
			must(t, err != nil, "weak token accepted")
		}

		c2, w2, _, _ := localFixture(t)
		loop2, _ := startLoop(t, c2)
		handler := deviceHandlerFor(t, loop2, testToken)
		for _, bad := range []string{`{"device_id":"` + strings.Repeat("x", 4096) + `"}`, `{"device_id":"x","command":"execute"}`, `{} {}`} {
			r := httptest.NewRequest("POST", "/v1/accept", strings.NewReader(bad))
			r.Header.Set("Authorization", "Bearer "+testToken)
			resp := httptest.NewRecorder()
			handler.ServeHTTP(resp, r)
			must(t, resp.Code == http.StatusBadRequest, resp.Code)
		}
		must(t, len(w2.events) == 0, "invalid requests provisioned")
	})

	for _, source := range []string{"request", "shutdown"} {
		t.Run("bounds_detached_calls/"+source, func(t *testing.T) {
			c, _, _ := newFixture(t)
			lifetime, stop := context.WithCancel(t.Context())
			reqCtx, cancel := context.WithCancel(t.Context())
			defer cancel()
			loop := newCoordinatorLoop(lifetime, c)
			startLoops(t, stop, []*coordinatorLoop{loop})
			if source == "shutdown" {
				reqCtx, cancel = context.WithoutCancel(lifetime), stop
			}
			err := loop.invoke(reqCtx, func(ctx context.Context) error {
				deadline, ok := ctx.Deadline()
				must(t, ok && time.Until(deadline) <= 60*time.Second, "no bounded deadline")
				cancel()
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(5 * time.Second):
					return errors.New("missed cancellation")
				}
			})
			must(t, errors.Is(err, context.Canceled), err)
		})
	}

	t.Run("concurrent_accepts_register_once", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		loop, _ := startLoop(t, c)
		results := make(chan error, 2)
		for range 2 {
			go func() {
				results <- loop.invoke(t.Context(), func(ctx context.Context) error { _, err := c.acceptDevice(ctx, req); return err })
			}()
		}
		accepted := 0
		for range 2 {
			if err := <-results; err == nil {
				accepted++
			} else {
				assertDevErr(t, err, http.StatusGone)
			}
		}
		must(t, accepted == 1 && len(w.events) == 1 && w.events[0] == "register", accepted, w.events)
	})
}

func TestLocalOfferTimers(t *testing.T) {
	t.Run("phase_lifetimes_fallback_and_acceptance_budget", func(t *testing.T) {
		for _, p := range []struct {
			name     localPhase
			lifetime time.Duration
		}{{localOffered, offerLifetime}, {localAccepted, registrationLifetime}, {localIssued, localStartupLifetime}} {
			synctest.Test(t, func(t *testing.T) {
				for _, tc := range []struct {
					rem time.Duration
					exp bool
				}{{-time.Nanosecond, true}, {0, true}, {p.lifetime / 2, false}, {p.lifetime, false}, {p.lifetime + time.Nanosecond, true}} {
					must(t, (&localLease{Phase: p.name, Expires: time.Now().Add(tc.rem)}).expired() == tc.exp, p.name, tc.rem)
				}
			})
		}
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			var logs bytes.Buffer
			c.logger = slog.New(slog.NewTextHandler(&logs, nil))
			loop, stop := startOfferLoop(t, c)
			defer stop()
			synctest.Wait()
			time.Sleep(4 * time.Second)
			synctest.Wait()
			must(t, len(w.events) == 0, "offer expired early")
			mustInvoke(t, loop, func(context.Context) error { c.device.pollNow(0); return nil })
			time.Sleep(time.Second)
			synctest.Wait()
			must(t, w.dispatched == 1 && singleLease(c.state).Local == nil && singleLease(c.state).RunID == 99, "timer did not dispatch fallback")
			assertDevErr(t, loop.invoke(t.Context(), func(ctx context.Context) error { _, err := c.acceptDevice(ctx, req); return err }), http.StatusGone)
			time.Sleep(time.Minute)
			synctest.Wait()
			must(t, w.dispatched == 1 && strings.Contains(logs.String(), "Local offer expired; using hosted fallback") && strings.Contains(logs.String(), "offer_age=5s"), logs.String())
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			var logs bytes.Buffer
			c.logger = slog.New(slog.NewTextHandler(&logs, nil))
			loop, stop := startOfferLoop(t, c)
			defer stop()
			synctest.Wait()
			time.Sleep(4 * time.Second)
			var regWin time.Duration
			w.beforeGenerate = func() { regWin = time.Until(singleLease(c.state).Local.Expires); time.Sleep(10 * time.Second) }
			mustInvoke(t, loop, func(ctx context.Context) error {
				cred, err := c.acceptDevice(ctx, req)
				must(t, err == nil && cred.JIT == "private-jit", err)
				return nil
			})
			must(t, regWin == 30*time.Second, regWin)
			time.Sleep(time.Minute)
			synctest.Wait()
			must(t, w.dispatched == 0 && singleLease(c.state).Local.Phase == localIssued && len(w.events) == 1 && strings.Contains(logs.String(), "accept_latency=4s"), logs.String())
		})
	})

	for _, retract := range []bool{false, true} {
		t.Run(map[bool]string{false: "stopped", true: "retracted"}[retract], func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _, _ := localFixture(t)
				loop, stop := startOfferLoop(t, c)
				synctest.Wait()
				time.Sleep(4 * time.Second)
				if retract {
					defer stop()
					must(t, mustLoopDemand(t, loop, 0) == 0, "expected 0")
				} else {
					stop()
				}
				time.Sleep(time.Minute)
				synctest.Wait()
				must(t, len(w.events) == 0, "inactive offer provisioned")
			})
		})
	}

	for _, elapsed := range []time.Duration{3 * time.Second, 10 * time.Second} {
		t.Run("restored_deadline/"+elapsed.String(), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store, _ := localFixture(t)
				time.Sleep(elapsed)
				c.state = mustLoad(t, store, c.state.Config)
				loop, stop := startOfferLoop(t, c)
				defer stop()
				synctest.Wait()
				if elapsed < 5*time.Second {
					mustInvoke(t, loop, func(context.Context) error { must(t, w.dispatched == 0, "expired early"); return nil })
					time.Sleep(5*time.Second - elapsed)
					synctest.Wait()
				}
				must(t, w.dispatched == 1, "restored offer did not expire")
			})
		})
	}

	for _, phase := range []string{"save", "register", "dispatch"} {
		t.Run("timer_failure/"+phase, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store, _ := localFixture(t)
				switch phase {
				case "save":
					c.save = func(*state) error { return io.ErrUnexpectedEOF }
				case "register":
					w.generateErr = io.ErrUnexpectedEOF
				case "dispatch":
					w.dispatchErr = io.ErrUnexpectedEOF
				}
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				loop := newCoordinatorLoop(ctx, c)
				done := make(chan error, 1)
				go func() { done <- loop.run() }()
				mustLoopDemand(t, loop, 1)
				must(t, errors.Is(<-done, io.ErrUnexpectedEOF), "expected EOF")
				saved := mustLoad(t, store, c.state.Config)
				must(t, singleLease(saved) != nil && (phase != "save" || (singleLease(saved).Local != nil && singleLease(c.state).Local != nil && len(w.events) == 0)) && (phase != "dispatch" || singleLease(saved).DispatchIntent), "lost recovery state")
			})
		})
	}

	for _, phase := range []string{"accepted", "cleanup"} {
		t.Run("restored_cleanup_no_demand/"+phase, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store, req := localFixture(t)
				delay := cleanupRetryDelay
				if phase == "accepted" {
					w.generateErr, delay = context.DeadlineExceeded, registrationLifetime
					_, err := c.acceptDevice(t.Context(), req)
					must(t, err != nil, "registration did not fail")
				} else {
					mustAccept(t, c, req)
					w.onRunnerBusy = busyErr(context.DeadlineExceeded)
					must(t, c.completeDevice(t.Context(), req) != nil, "cleanup did not fail")
				}
				c.state, w.generateErr, w.onRunnerBusy = mustLoad(t, store, c.state.Config), nil, nil
				ctx, cancel := context.WithCancel(t.Context())
				loop := newCoordinatorLoop(ctx, c)
				startLoops(t, cancel, []*coordinatorLoop{loop})
				synctest.Wait()
				time.Sleep(delay)
				synctest.Wait()
				must(t, singleLease(c.state) == nil && c.device.slots[0].owner == "" && w.runner == nil && w.dispatched == 0, "restored cleanup failed")
			})
		})
	}

	t.Run("restored_wait_replacement_deadline_and_availability", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, _ := localFixture(t)
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			startLoops(t, cancel, []*coordinatorLoop{loop})
			time.Sleep(time.Minute)
			synctest.Wait()
			must(t, len(w.events) == 0 && mustLoopDemand(t, loop, 0) == 0, "provisioned without demand")
			time.Sleep(time.Minute)
			synctest.Wait()
			must(t, singleLease(c.state) == nil && len(w.events) == 0, "retracted offer provisioned")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _, _ := localFixture(t)
			loop, stop := startOfferLoop(t, c)
			defer stop()
			time.Sleep(4 * time.Second)
			mustLoopDemand(t, loop, 0)
			mustInvoke(t, loop, func(context.Context) error { c.device.pollNow(0); return nil })
			mustLoopDemand(t, loop, 1)
			time.Sleep(time.Second)
			mustInvoke(t, loop, func(context.Context) error {
				must(t, len(w.events) == 0, "previous timer expired new offer")
				return nil
			})
			time.Sleep(4 * time.Second)
			synctest.Wait()
			must(t, w.dispatched == 1, "replacement offer did not expire")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := newFixture(t)
			c.state.Config.DeviceID = testDevice
			c.device.pollNow(0)
			time.Sleep(21 * time.Second)
			mustDemand(t, c, 1)
			must(t, singleLease(c.state).Local != nil && len(w.events) == 0 && time.Until(singleLease(c.state).Local.Expires) == 5*time.Second, "availability expired early")
		})
	})
}

func TestLocalAuthorization(t *testing.T) {
	t.Run("identity_revocation_and_progress_durability", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		must(t, !mustRenew(t, c, req).Continue, "unaccepted renewed")
		mustAccept(t, c, req)
		must(t, mustRenew(t, c, req).Continue, "issued not renewed")
		wrong := req
		wrong.Owner = "other"
		_, err := c.renewDevice(t.Context(), wrong)
		must(t, err != nil, "wrong identity renewed")
		expireLocal(c, req.Runner, time.Second)
		must(t, !mustRenew(t, c, req).Continue, "expired renewed")
		w.busy = true
		must(t, mustRenew(t, c, req).Continue, "busy not renewed")
		w.busy = false
		_, err = c.renewDevice(t.Context(), req)
		assertDevErr(t, err, http.StatusServiceUnavailable)
		must(t, mustDemand(t, c, 1) == 1 && w.dispatched == 0, "duplicate execution")

		c2, w2, store2, req2 := localFixture(t)
		mustAccept(t, c2, req2)
		id := singleLease(c2.state).RunnerID
		mustJobCompleted(t, c2, req2.Runner, id, 0, "")
		c2.state, w2.busy = mustLoad(t, store2, c2.state.Config), true
		mustJobStarted(t, c2, req2.Runner, id, 0)
		must(t, !mustRenew(t, c2, req2).Continue, "completed job renewed")
		w2.assignedJobs = 0
		must(t, mustDemand(t, c2, 1) == 1 && w2.dispatched == 0, "bypassed guest ack")

		c3, w3, store3, req3 := localFixture(t)
		mustAccept(t, c3, req3)
		id3 := singleLease(c3.state).RunnerID
		for _, job := range []*scaleset.JobCompleted{{RunnerName: "another", RunnerID: id3}, {RunnerName: req3.Runner, RunnerID: id3 + 1}} {
			noErr(t, c3.HandleJobCompleted(t.Context(), job))
		}
		must(t, !singleLease(c3.state).Local.JobStarted && !singleLease(c3.state).Local.JobCompleted, "unrelated job changed auth")
		w3.busy, c3.save = true, func(*state) error { return errors.New("disk failure") }
		_, err = c3.renewDevice(t.Context(), req3)
		must(t, err != nil && !singleLease(c3.state).Local.JobStarted, "granted auth after failed save")
		c3.save = store3.save
		noErr(t, c3.assigned(singleLease(c3.state).Name).beginCleanup(""))
		must(t, !mustRenew(t, c3, req3).Continue, "cleanup renewed")
	})

	t.Run("completion_revokes_renewal_and_wrong_slot_denied", func(t *testing.T) {
		c, _, store, req := localFixture(t)
		mustAccept(t, c, req)
		id := singleLease(c.state).RunnerID
		mustJobCompleted(t, c, req.Runner, id, 0, "Succeeded")
		// Legacy journals carrying retired job_succeeded must still load during interrupted upgrades,
		// while unknown fields and non-boolean job_succeeded remain rejected.
		raw, err := store.root.ReadFile("state.json")
		noErr(t, err)
		for _, bad := range []string{
			strings.Replace(string(raw), `"job_completed":true`, `"job_completed":true,"unknown_field":true`, 1),
			strings.Replace(string(raw), `"job_completed":true`, `"job_completed":true,"job_succeeded":"yes"`, 1),
		} {
			noErr(t, store.root.WriteFile("state.json", []byte(bad), 0o600))
			_, err := store.load(c.state.Config)
			must(t, err != nil, "strict localLease decoder accepted invalid journal")
		}
		patched := strings.Replace(string(raw), `"job_completed":true`, `"job_completed":true,"job_succeeded":true`, 1)
		must(t, patched != string(raw), "missing job_completed field")
		noErr(t, store.root.WriteFile("state.json", []byte(patched), 0o600))
		c.state = mustLoad(t, store, c.state.Config)
		must(t, !mustRenew(t, c, req).Continue, "completed job renewed")
		wrong := req
		wrong.Slot++
		must(t, !mustRenew(t, c, wrong).Continue, "wrong slot renewed")
	})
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
				_, err := c.acceptDevice(t.Context(), req)
				must(t, err != nil, "expected interrupted registration")
				w.generateErr = nil
				c.hostedDisabled = tc.blocked
				if tc.localOnly {
					c.state.Config.LocalOnly, c.state.Config.Fallback = true, ""
				}
				loop, router := startLoop(t, c)
				if tc.localOnly {
					router.queue.setPolling(0, true)
				}
				w.assignedJobs, w.demandErr = tc.live, tc.readErr
				mustLoopDemand(t, loop, 1)
				time.Sleep(registrationLifetime)
				synctest.Wait()
				must(t, c.state.Leases[req.Runner] == nil && w.dispatched == tc.wantDispatch && w.demandCalls > 0,
					"unexpected expiry reconciliation", c.names(), w.dispatched, w.demandCalls)
				if tc.localOnly {
					must(t, len(c.state.Leases) == 0, "local offer placed on stale demand")
				}
				if tc.blocked {
					must(t, slices.Contains(router.queue.waiting, c.state.Owner), "owner missing from capacity queue")
				}
				if tc.readErr != nil {
					must(t, !c.demandRetryAt.IsZero(), "demand retry was not armed")
				}
			})
		})
	}
}

func TestStaleLocalProbeWaitsForOutstandingOffer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, w, _ := concurrentFixture(t, 2)
		w.assignedJobs = 2
		started, offer := issuedWithSiblingOffer(t, c, 2)
		mustJobStarted(t, c, started.Runner, c.state.Leases[started.Runner].RunnerID, 0)
		c.localProbeAfter[started.Runner] = time.Now()
		var probed string
		w.onGetRunner = func(ctx context.Context, name string) (*scaleset.RunnerReference, error) {
			probed = name
			<-ctx.Done()
			return nil, ctx.Err()
		}
		loop, router := startLoop(t, c)
		accepted := make(chan *httptest.ResponseRecorder, 1)
		go func() {
			time.Sleep(time.Second)
			accepted <- requestDevice(router.deviceHandler(testToken), "accept", requestFor(offer))
		}()
		mustLoopDemand(t, loop, 2)
		response := <-accepted
		mustf(t, response.Code == http.StatusOK, "timely acceptance returned HTTP %d: %s", response.Code, response.Body.String())
		mustLoopDemand(t, loop, 2)
		must(t, probed == started.Runner, "stale runner was not probed after acceptance")
	})
}

func TestStrandedStartedLeaseRequiresConfirmedAbsence(t *testing.T) {
	for _, result := range []string{"absent", "present", "lookup failure"} {
		t.Run(result, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store := concurrentFixture(t, 1)
				req := issueLocal(t, c, 0, 1)
				id := c.state.Leases[req.Runner].RunnerID
				mustJobStarted(t, c, req.Runner, id, 0)
				time.Sleep(time.Minute)
				must(t, mustRenew(t, c, req).Continue, "cached renewal denied")
				if result != "present" {
					delete(w.runners, req.Runner)
				}
				if result == "lookup failure" {
					w.lookupErr = errors.New("offline")
				}
				time.Sleep(localContactGrace - time.Minute)
				mustDemand(t, c, 1)
				must(t, !c.state.Leases[req.Runner].Local.Fenced, "cached renewal did not extend grace")
				time.Sleep(time.Minute + time.Second)
				mustDemand(t, c, 1)
				wantFence := result == "absent"
				got := mustLoad(t, store, c.state.Config).Leases[req.Runner].Local
				must(t, got.Fenced == wantFence && (w.dispatched == 1) == wantFence && c.device.slots[0].runner == req.Runner,
					"unexpected stale reconciliation", got, w.dispatched)
				if wantFence {
					must(t, w.demandCalls > 0 && !mustRenew(t, c, req).Continue, "fenced lease was renewed or replaced without live demand")
					mustJobCompleted(t, c, req.Runner, id, 54321, "succeeded")
					got = mustLoad(t, store, c.state.Config).Leases[req.Runner].Local
					must(t, got.JobCompleted && got.WorkflowRunID == 54321, "late completion lost", got)
					mustComplete(t, c, req)
					must(t, c.device.slots[0].owner == "", "completion retained fenced slot")
				}
			})
		})
	}
}

func TestExpiredStartupRemainsRetractedOnReload(t *testing.T) {
	for _, cause := range []string{"surplus", "renew"} {
		t.Run(cause, func(t *testing.T) {
			c, w, store, req := localFixture(t)
			mustAccept(t, c, req)
			if cause == "renew" {
				c.state.Leases[req.Runner].Local.Expires = time.Now().Add(2 * localStartupLifetime)
			}
			writes := 0
			c.save = func(s *state) error {
				writes++
				return store.save(s)
			}
			for range 2 {
				if cause == "surplus" {
					mustDemand(t, c, 0)
				} else {
					must(t, !mustRenew(t, c, req).Continue, "expired idle runner renewed")
				}
			}
			c.state = mustLoad(t, store, c.state.Config)
			must(t, c.state.Leases[req.Runner].Local.Expires.Equal(expiredSentinel) && writes == 1,
				"expiry was not durably retracted exactly once", writes)
			w.busy = true
			must(t, mustRenew(t, c, req).Continue && c.state.Leases[req.Runner].Local.JobStarted, "busy runner was not promoted")
		})
	}
}

func TestAcceptedLocalKeepsQueueServingAfterCleanupFailure(t *testing.T) {
	c, w, _, req := localFixture(t)
	w.generateErr = context.DeadlineExceeded
	_, err := c.acceptDevice(t.Context(), req)
	must(t, err != nil, "expected interrupted registration")
	w.generateErr = nil
	c.state.Leases[req.Runner].Local.Expires = expiredSentinel
	w.runner = &scaleset.RunnerReference{ID: 7, Name: req.Runner, RunnerScaleSetID: c.state.ScaleSetID + 1}
	mustDemand(t, c, 1)
	must(t, c.paused != nil && strings.Contains(c.paused.Error(), "identity does not match"), "permanent cleanup failure did not pause provisioning", c.paused)
	must(t, len(c.state.Leases) == 1 && c.state.Leases[req.Runner].Local.Phase == localAccepted && c.device.slots[0].runner == req.Runner,
		"cleanup failure lost accepted reservation")
}
