package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestExpiredContextPreDispatchRecovery(t *testing.T) {
	for _, stage := range []string{"after-secret", "during-dispatch-save"} {
		for _, mode := range []string{"cancel", "deadline"} {
			for _, recoverOnly := range []bool{false, true} {
				t.Run(fmt.Sprintf("%s/%s/recover=%v", stage, mode, recoverOnly), func(t *testing.T) {
					synctest.Test(t, func(t *testing.T) {
						c, w, store := newFixture(t)
						ctx, cancel := context.WithCancel(t.Context())
						defer cancel()
						lifetime, stop := context.WithCancel(t.Context())
						loop := newCoordinatorLoop(lifetime, c)
						done := make(chan struct{})
						go func() { defer close(done); loop.run() }()
						defer func() { stop(); <-done }()
						wantErr := context.Canceled
						if mode == "deadline" {
							wantErr = context.DeadlineExceeded
						}
						if stage == "after-secret" {
							w.afterSecret = cancel
							if mode == "deadline" {
								w.afterSecret = func() { time.Sleep(61 * time.Second) }
							}
						} else {
							if mode == "deadline" {
								w.afterSecret = func() { time.Sleep(59 * time.Second) }
							}
							c.save = func(s *state) error {
								if singleLease(s) != nil && singleLease(s).DispatchIntent && !singleLease(s).CleanupIntent {
									if mode == "deadline" {
										time.Sleep(2 * time.Second)
									} else {
										cancel()
									}
								}
								return store.save(s)
							}
						}
						w.dispatchErr = wantErr
						_, err := loop.HandleDesiredRunnerCount(ctx, 1)
						must(t, errors.Is(err, wantErr), "lost cancellation identity", err)
						stop()
						<-done
						saved := mustLoad(t, store, testConfig)
						if stage == "after-secret" {
							must(t, singleLease(saved) != nil && !singleLease(saved).DispatchIntent && singleLease(saved).RunnerID == 0 && !singleLease(c.state).DispatchIntent && w.dispatched == 0 && w.secret == "private-jit", "after-secret state invalid")
						} else {
							must(t, singleLease(saved) != nil && singleLease(saved).CleanupIntent && singleLease(saved).RunID == 0 && w.dispatched == 0 && w.runner != nil && w.secret != "", "during-dispatch-save state invalid")
						}
						c.state, c.save, w.afterSecret, w.dispatchErr = saved, store.save, nil, nil
						if stage == "after-secret" && !recoverOnly {
							mustDemand(t, c, 1)
						} else {
							ok, err := c.reconcile(t.Context(), recoverOnly)
							must(t, err == nil && ok, ok, err)
						}
						must(t, singleLease(c.state) == nil && w.runner == nil && w.secret == "" && w.dispatched == 0 && w.findCalls == 0, "restart did not clean up")
					})
				})
			}
		}
	}
}

func TestPreDispatchSaveFailuresAndCleanupBarriers(t *testing.T) {
	t.Run("unattempted_cleanup_and_published_sync_failures", func(t *testing.T) {
		c, w, store := newFixture(t)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		failure := errors.New("disk full")
		c.save = func(s *state) error {
			if singleLease(s) != nil && singleLease(s).CleanupIntent {
				return failure
			}
			if singleLease(s) != nil && singleLease(s).DispatchIntent {
				cancel()
			}
			return store.save(s)
		}
		_, err := c.HandleDesiredRunnerCount(ctx, 1)
		must(t, errors.Is(err, context.Canceled) && errors.Is(err, failure), err)
		saved := mustLoad(t, store, testConfig)
		must(t, singleLease(saved) != nil && singleLease(saved).DispatchIntent && !singleLease(saved).CleanupIntent && !singleLease(c.state).CleanupIntent && w.dispatched == 0 && w.runner != nil && w.secret != "", "failed cleanup save lost obligation")

		c2, w2, store2 := newFixture(t)
		syncErr := errors.New("directory sync failed after rename")
		c2.save = func(s *state) error {
			if err := store2.save(s); err != nil {
				return err
			}
			if singleLease(s) != nil && singleLease(s).DispatchIntent && !singleLease(s).CleanupIntent {
				return syncErr
			}
			return nil
		}
		_, err = c2.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, syncErr), err)
		saved2 := mustLoad(t, store2, testConfig)
		must(t, singleLease(saved2) != nil && singleLease(saved2).CleanupIntent && w2.dispatched == 0 && w2.runner != nil && w2.secret != "", "published unattempted dispatch did not enter cleanup")
		c2.state, c2.save = saved2, store2.save
		mustDemand(t, c2, 1)
		must(t, singleLease(c2.state) == nil && w2.dispatched == 0 && w2.findCalls == 0 && w2.runner == nil && w2.secret == "", "restart did not clean up")
	})

	t.Run("durable_intent_rejection_run_id_and_conclusion_barriers", func(t *testing.T) {
		failure := errors.New("disk full")

		c, w, store := newFixture(t)
		w.secretErr = errors.New("upload interrupted")
		_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil, "expected interrupted provisioning")
		c.save = func(*state) error { return failure }
		_, err = c.reconcile(t.Context(), true)
		must(t, errors.Is(err, failure) && w.runner != nil && !singleLease(c.state).CleanupIntent && !singleLease(mustLoad(t, store, testConfig)).CleanupIntent, "deletion occurred before durable intent")

		c2, w2, store2 := newFixture(t)
		w2.onDispatch = testAPI(t, func(resp http.ResponseWriter, _ *http.Request) { resp.WriteHeader(http.StatusForbidden) }).dispatch
		c2.save = func(s *state) error {
			if singleLease(s) != nil && singleLease(s).CleanupIntent {
				return failure
			}
			return store2.save(s)
		}
		_, err = c2.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, failure), err)
		saved2 := mustLoad(t, store2, testConfig)
		must(t, singleLease(saved2).DispatchIntent && !singleLease(saved2).CleanupIntent && !singleLease(c2.state).CleanupIntent && w2.runner != nil && w2.secret != "", "failed rejection persistence lost obligation")

		c3, w3, store3 := newFixture(t)
		c3.save = func(s *state) error {
			if singleLease(s) != nil && singleLease(s).RunID != 0 {
				return failure
			}
			return store3.save(s)
		}
		_, err = c3.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, failure), err)
		saved3 := mustLoad(t, store3, testConfig)
		must(t, singleLease(saved3).RunID == 0 && singleLease(saved3).DispatchIntent, "lost dispatch intent")
		c3.state, c3.save = saved3, store3.save
		mustDemand(t, c3, 1)
		must(t, w3.dispatched == 1 && w3.findCalls == 1 && singleLease(c3.state).RunID == 99, "lost run ID not reconciled")

		c4, w4, store4 := newFixture(t)
		mustDemand(t, c4, 1)
		w4.run.DisplayTitle, w4.deleteErr = "Runner bootstrap prototype", errors.New("cleanup interrupted")
		finishRun(w4.run, "startup_failure")
		_, err = c4.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, w4.deleteErr), err)
		saved4 := mustLoad(t, store4, testConfig)
		must(t, singleLease(saved4).CleanupIntent && singleLease(saved4).Conclusion == "startup_failure", "lost terminal conclusion")
		c4.state, w4.deleteErr, w4.getErr = saved4, nil, errors.New("workflow API unavailable")
		_, err = c4.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil && strings.Contains(err.Error(), "concluded startup_failure"), err)
		must(t, singleLease(c4.state) == nil && w4.runner == nil && w4.secret == "" && w4.dispatched == 1, "terminal cleanup did not finish")
	})
}

func TestRecoveryWorkflowVerificationAndCancellation(t *testing.T) {
	t.Run("retains_run_from_another_workflow", func(t *testing.T) {
		c, w, _ := newFixture(t)
		mustDemand(t, c, 1)
		api := testAPI(t, func(resp http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(resp, `{"id":99,"path":".github/workflows/ci.yml","status":"in_progress"}`)
		})
		w.onGetRun, w.onFindRun = api.getRun, api.findRun
		before := len(w.events)
		done, err := c.reconcile(t.Context(), true)
		must(t, !done && err != nil && !singleLease(c.state).CleanupIntent && w.runner != nil && w.secret != "" && len(w.events) == before, "another workflow accepted")
	})

	serverNow := time.Date(2026, time.September, 15, 12, 0, 0, 0, time.UTC)
	for _, status := range []string{"queued", "in_progress"} {
		for _, age := range []time.Duration{time.Minute, time.Hour, 24 * time.Hour} {
			for _, discover := range []bool{false, true} {
				t.Run(fmt.Sprintf("age/%s/%v/discover=%v", status, age, discover), func(t *testing.T) {
					c, w, store := newFixture(t)
					mustDemand(t, c, 1)
					singleLease(c.state).Created = serverNow.Add(-age)
					if discover {
						singleLease(c.state).RunID = 0
					}
					noErr(t, store.save(c.state))
					c.state = mustLoad(t, store, testConfig)
					api := testAPI(t, func(resp http.ResponseWriter, _ *http.Request) {
						resp.Header().Set("Date", serverNow.Format(http.TimeFormat))
						run := map[string]any{"id": 99, "path": ".github/workflows/runner-bootstrap.yml", "display_title": "Bootstrap " + singleLease(c.state).Name, "status": status, "created_at": serverNow.Add(-age)}
						if discover {
							_ = json.NewEncoder(resp).Encode(map[string]any{"workflow_runs": []any{run}})
						} else {
							_ = json.NewEncoder(resp).Encode(run)
						}
					})
					w.onGetRun, w.onFindRun = api.getRun, api.findRun
					mustDemand(t, c, 1)
					must(t, w.events[len(w.events)-1] != "cancel" && w.dispatched == 1 && singleLease(c.state) != nil && w.secret != "", "age triggered cancel/cleanup")
				})
			}
		}
	}

	for _, recoverOnly := range []bool{false, true} {
		t.Run(fmt.Sprintf("rejected_dispatch/recover=%v", recoverOnly), func(t *testing.T) {
			c, w, store := newFixture(t)
			requests := 0
			w.onDispatch = testAPI(t, func(resp http.ResponseWriter, _ *http.Request) { requests++; resp.WriteHeader(http.StatusForbidden) }).dispatch
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, hasHTTPStatus(err, http.StatusForbidden), "expected dispatch rejection")
			c.state = mustLoad(t, store, testConfig)
			must(t, singleLease(c.state).CleanupIntent && singleLease(c.state).Conclusion == "rejected", "rejection not durable")
			done, err := c.reconcile(t.Context(), recoverOnly)
			must(t, err == nil && done && singleLease(c.state) == nil && w.runner == nil && w.secret == "" && requests == 1, done, err)
		})
	}

	for _, consumed := range []int{0, 1, -1} {
		for _, recoverOnly := range []bool{false, true} {
			t.Run(fmt.Sprintf("payload_consumption=%d/recover=%v", consumed, recoverOnly), func(t *testing.T) {
				c, w, store := newFixture(t)
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				var body io.ReadCloser
				api := &githubAPI{base: "https://example.invalid", client: &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
					body = r.Body
					if consumed == 1 {
						_, _ = io.ReadFull(body, make([]byte, 1))
					} else if consumed == -1 {
						_, _ = io.Copy(io.Discard, body)
					}
					cancel()
					return nil, r.Context().Err()
				})}}
				w.onDispatch = api.dispatch
				_, err := c.HandleDesiredRunnerCount(ctx, 1)
				must(t, errors.Is(err, context.Canceled), err)
				n, _ := body.Read(make([]byte, 1))
				must(t, n == 0, "body readable after classification")
				c.state = mustLoad(t, store, testConfig)
				must(t, singleLease(c.state).CleanupIntent == (consumed == 0), "cleanup intent mismatch")
				done, err := c.reconcile(t.Context(), recoverOnly)
				if consumed == 0 {
					must(t, err == nil && done && singleLease(c.state) == nil && w.runner == nil && w.secret == "" && w.findCalls == 0, done, err)
				} else {
					must(t, err != nil && !done && singleLease(c.state) != nil && w.runner != nil && w.secret != "", done, err)
				}
			})
		}
	}

	for _, fail := range []string{"delete-secret", "clear-state"} {
		t.Run("interrupted_undispatched/"+fail, func(t *testing.T) {
			c, w, store := newFixture(t)
			w.secretErr = errors.New("lost")
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, err != nil, "expected error")
			w.secretErr, w.secret = nil, "private-jit"
			failure := errors.New("cleanup interrupted")
			if fail == "delete-secret" {
				w.deleteErr = failure
			} else {
				c.save = func(s *state) error {
					if singleLease(s) == nil {
						return failure
					}
					return store.save(s)
				}
			}
			_, err = c.reconcile(t.Context(), true)
			must(t, errors.Is(err, failure) && w.runner == nil, err)
			c.state, c.save, w.deleteErr = mustLoad(t, store, testConfig), store.save, nil
			must(t, singleLease(c.state).CleanupIntent, "cleanup intent lost")
			mustDemand(t, c, 1)
			must(t, singleLease(c.state) == nil && w.dispatched == 0 && w.secret == "", "resumed provisioning after deletion")
		})
	}

	for _, registered := range []bool{false, true} {
		for _, recoverOnly := range []bool{false, true} {
			t.Run(fmt.Sprintf("missing_workflow/reg=%v/recover=%v", registered, recoverOnly), func(t *testing.T) {
				c, w, store := newFixture(t)
				mustDemand(t, c, 1)
				c.state, w.getErr = mustLoad(t, store, testConfig), &missingWorkflowRun{id: 99}
				if !registered {
					w.runner = nil
				}
				done, err := c.reconcile(t.Context(), recoverOnly)
				if registered {
					must(t, err != nil && !done && !singleLease(c.state).CleanupIntent && w.secret != "" && w.runner != nil, done, err)
				} else {
					must(t, done && (err == nil) == recoverOnly && singleLease(c.state) == nil && w.secret == "" && w.dispatched == 1, done, err)
				}
			})
		}
	}

	for _, mode := range []string{"deleted", "access-lost", "invalid-list", "still-listed"} {
		t.Run("missing_access/"+mode, func(t *testing.T) {
			c, w, _ := newFixture(t)
			mustDemand(t, c, 1)
			w.runner = nil
			api := testAPI(t, func(resp http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/repos/example/infrastructure/actions/runs/99" || mode == "access-lost" {
					resp.WriteHeader(http.StatusNotFound)
					return
				}
				fmt.Fprint(resp, map[string]string{"deleted": `{"workflow_runs":[]}`, "invalid-list": `{}`, "still-listed": `{"workflow_runs":[{"id":99}]}`}[mode])
			})
			w.onGetRun, w.onFindRun = api.getRun, api.findRun
			done, err := c.reconcile(t.Context(), true)
			if mode == "deleted" {
				must(t, err == nil && done && singleLease(c.state) == nil && w.secret == "", done, err)
			} else {
				must(t, err != nil && !done && singleLease(c.state) != nil && !singleLease(c.state).CleanupIntent && w.secret != "", done, err)
			}
		})
	}

	for _, dispatched := range []bool{false, true} {
		t.Run(fmt.Sprintf("zero_demand/dispatched=%v", dispatched), func(t *testing.T) {
			c, w, store := newFixture(t)
			if !dispatched {
				w.secretErr = errors.New("interrupted")
			}
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, (err == nil) == dispatched, err)
			c.state, w.secretErr = mustLoad(t, store, testConfig), nil
			n := mustDemand(t, c, 0)
			if dispatched {
				must(t, n == 1 && singleLease(c.state) != nil && w.runner != nil && w.secret != "" && w.dispatched == 1 && w.events[len(w.events)-1] != "cancel", "interrupted dispatched bootstrap")
			} else {
				must(t, n == 0 && singleLease(c.state) == nil && w.runner == nil && w.secret == "" && w.dispatched == 0, "did not clean undispatched lease")
			}
		})
	}

	for _, mode := range []string{"completed", "startup_failure", "running", "read-failed", "wrong-id", "missing", "non-conflict"} {
		t.Run("cancel_conflict/"+mode, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store := newFixture(t)
				mustDemand(t, c, 1)
				w.cancelErr = &apiError{http.StatusConflict}
				if mode == "non-conflict" {
					w.cancelErr = &apiError{http.StatusForbidden}
				}
				w.beforeCancel = func() {
					switch mode {
					case "completed":
						finishRun(w.run, "success")
					case "startup_failure":
						w.run.DisplayTitle = "Runner bootstrap prototype"
						finishRun(w.run, "startup_failure")
					case "read-failed":
						w.getErr = errors.New("cannot read run")
					case "wrong-id":
						w.run.Status = "completed"
						w.run.ID++
					case "missing":
						w.run = nil
					}
				}
				done, err := c.reconcile(t.Context(), true)
				if mode == "completed" || mode == "startup_failure" {
					must(t, err == nil && done && len(mustLoad(t, store, testConfig).Leases) == 0 && w.runner == nil && w.secret == "" && w.getCalls == 2 && w.findCalls == 0, done, err)
					return
				}
				wantReads := 2
				if mode == "non-conflict" {
					wantReads = 1
				}
				must(t, !done && (err == nil) == (mode == "running") && !singleLease(c.state).CleanupIntent && w.runner != nil && w.secret != "" && w.getCalls == wantReads, done, err, w.getCalls)
			})
		})
	}
}

func TestLocalRecovery(t *testing.T) {
	t.Run("completion_retry_and_demand_refresh", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			mustAccept(t, c, req)
			w.onRunnerBusy = busyErr(context.DeadlineExceeded)
			must(t, c.completeDevice(t.Context(), req) != nil && singleLease(c.state).CleanupIntent, "cleanup intent missing")
			w.assignedJobs = 0
			must(t, mustDemand(t, c, 1) == 1, "lost pending cleanup")
			w.onRunnerBusy = nil
			time.Sleep(cleanupRetryDelay)
			must(t, mustDemand(t, c, 1) == 0, "cleanup did not finish")
			w.assignedJobs = 1
			must(t, mustDemand(t, c, 1) == 1 && w.dispatched == 1, w.dispatched)
		})
		c, w, _, req := localFixture(t)
		mustAccept(t, c, req)
		mustComplete(t, c, req)
		w.assignedJobs = 0
		c.device.pollNow(0)
		for range 3 {
			must(t, mustDemand(t, c, 1) == 0 && singleLease(c.state) == nil, "cached count reclaimed capacity")
		}
		must(t, w.demandCalls == 3 && c.device.slots[0].owner == "", w.demandCalls)
		w.demandErr = context.DeadlineExceeded
		mustDemand(t, c, 1)
		must(t, !c.demandRetryAt.IsZero() && c.device.slots[0].owner == "", "failed refresh consumed capacity")
		c.demandRetryAt, w.demandErr, w.assignedJobs = time.Now(), nil, 1
		must(t, mustDemand(t, c, 1) == 1 && singleLease(c.state).Local != nil, "fresh demand did not create offer")
	})

	t.Run("zero_demand_revokes_idle_startup_retains_capacity", func(t *testing.T) {
		c, w, store, req := localFixture(t)
		mustAccept(t, c, req)
		must(t, mustDemand(t, c, 0) == 1, "lost capacity")
		saved := mustLoad(t, store, c.state.Config)
		must(t, singleLease(saved) != nil && singleLease(saved).Local.expired() && c.device.slots[0].owner == c.state.Owner, "retraction lost reservation")
		must(t, !mustRenew(t, c, req).Continue, "idle runner retained startup auth")
		w.busy = true
		must(t, mustRenew(t, c, req).Continue, "running job interrupted")
		mustComplete(t, c, req)
		must(t, c.device.slots[0].owner == c.state.Owner && w.runner != nil, "busy completion released capacity")
		w.busy = false
		mustComplete(t, c, req)
		must(t, c.device.slots[0].owner != "", "replayed ack bypassed pending retry")
		c.cleanupRetry[req.Runner] = leaseRetry{until: time.Now()}
		mustComplete(t, c, req)
		must(t, c.device.slots[0].owner == "", "confirmed destruction kept capacity")
	})

	for _, expired := range []bool{false, true} {
		t.Run("accepted_cleanup/"+map[bool]string{false: "zero-demand", true: "expired"}[expired], func(t *testing.T) {
			c, w, _, req := localFixture(t)
			w.generateErr = context.DeadlineExceeded
			_, err := c.acceptDevice(t.Context(), req)
			must(t, err != nil, "expected failure")
			demand := 0
			if expired {
				expireLocal(c, req.Runner, time.Hour)
				demand = 1
			}
			must(t, mustDemand(t, c, demand) == 0 && singleLease(c.state) == nil && w.runner == nil, "registration retained")
		})
	}

	for _, phase := range []localPhase{localAccepted, localIssued} {
		t.Run("failed_save_no_memory_commit/"+string(phase), func(t *testing.T) {
			c, _, store, req := localFixture(t)
			failure := errors.New("disk failure")
			c.save = func(s *state) error {
				if singleLease(s).Local.Phase == phase {
					return failure
				}
				return store.save(s)
			}
			_, err := c.acceptDevice(t.Context(), req)
			must(t, errors.Is(err, failure), err)
			must(t, singleLease(c.state).Local.Phase != phase && singleLease(c.state).Local.Phase == singleLease(mustLoad(t, store, c.state.Config)).Local.Phase, "phase advanced")
		})
	}

	t.Run("expired_offer_failed_save_hold_logging_and_transient_classification", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		expireLocal(c, req.Runner, time.Hour)
		failure := errors.New("disk failure")
		c.save = func(*state) error { return failure }
		_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, errors.Is(err, failure) && singleLease(c.state).Local != nil && len(w.events) == 0, "failed save advanced")

		c2, w2, _, req2 := localFixture(t)
		mustAccept(t, c2, req2)
		w2.assignedJobs = 0
		var logs bytes.Buffer
		c2.logger = slog.New(slog.NewTextHandler(&logs, nil))
		expireLocal(c2, req2.Runner, time.Hour)
		for _, demand := range []int{0, 1, 0} {
			must(t, mustDemand(t, c2, demand) == 1, demand)
		}
		must(t, bytes.Count(logs.Bytes(), []byte("retains its slot")) == 1, logs.String())
		_, err = c2.reconcile(t.Context(), true)
		must(t, err != nil, "issued lease bypassed")

		disk := errors.New("disk failure")
		for _, tc := range []struct {
			err   error
			retry bool
		}{
			{context.DeadlineExceeded, true}, {&apiError{503}, true}, {&apiError{403}, false},
			{context.Canceled, false}, {errors.Join(context.DeadlineExceeded, disk), false},
			{fmt.Errorf("outer: %w", errors.Join(context.DeadlineExceeded, disk)), false}, {runnerStillBusy, true},
		} {
			must(t, transientFailure(tc.err) == tc.retry, tc.err)
		}
	})
}

func TestHostedCleanupScheduling(t *testing.T) {
	for _, limit := range []int{3, maximumAssignments} {
		for _, restart := range []bool{false, true} {
			t.Run(fmt.Sprintf("fresh_budgets/limit=%d/restart=%t", limit, restart), func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					c, w, store := multipleFallbackFixture(t, limit)
					demandN(t, c, limit, limit)
					active := c.state.Leases[c.names()[0]]
					for id, run := range w.runs {
						if id != active.RunID {
							finishRun(run, "success")
						}
					}
					if restart {
						for _, name := range c.names() {
							if name != active.Name {
								noErr(t, c.assigned(name).beginCleanup("success"))
							}
						}
						c.state = mustLoad(t, store, c.state.Config)
					}
					var budgets []time.Duration
					w.onDeleteSecret = func(ctx context.Context, _ string) error {
						deadline, _ := ctx.Deadline()
						budgets = append(budgets, time.Until(deadline))
						select {
						case <-ctx.Done():
							return ctx.Err()
						case <-time.After(25 * time.Second):
							return w.defaultDeleteSecret()
						}
					}
					w.onGetRun = func(ctx context.Context, id int64) (*workflowRun, error) {
						select {
						case <-ctx.Done():
							return nil, ctx.Err()
						case <-time.After(15 * time.Second):
							return w.defaultGetRun(id)
						}
					}
					w.assignedJobs = 1
					loop, _ := startLoop(t, c)
					must(t, mustLoopDemand(t, loop, limit) == limit-1, "wrong remaining")
					time.Sleep(time.Duration(limit) * 25 * time.Second)
					synctest.Wait()
					mustInvoke(t, loop, func(context.Context) error {
						must(t, len(c.state.Leases) == 1 && c.state.Leases[active.Name] != nil && len(w.runners) == 1 && c.paused == nil && w.dispatched == limit && len(budgets) == limit-1, budgets)
						for i, budget := range budgets {
							want := time.Minute
							if i == 0 && !restart {
								want -= 15 * time.Second
							}
							mustf(t, budget == want, "cleanup %d got %s want %s", i, budget, want)
						}
						return nil
					})
					saved := mustLoad(t, store, c.state.Config)
					must(t, len(saved.Leases) == 1 && saved.Leases[active.Name] != nil && !saved.Leases[active.Name].CleanupIntent, "journal corrupted")
				})
			})
		}
	}

	t.Run("deferred_identity_sibling_starvation_and_expired_offer_backoff", func(t *testing.T) {
		c, w, store := multipleFallbackFixture(t, 3)
		demandN(t, c, 3, 3)
		names := c.names()
		for _, run := range w.runs {
			finishRun(run, "success")
		}
		bad := c.state.Leases[names[2]]
		w.runs[bad.RunID].ID++
		must(t, mustDemand(t, c, 3) == 2 && c.verificationPaused(), c.paused)
		saved := mustLoad(t, store, c.state.Config)
		must(t, saved.Leases[names[1]].CleanupIntent && !saved.Leases[bad.Name].CleanupIntent, "cleanup intent wrong")
		before := w.getCalls
		must(t, mustDemand(t, c, 3) == 1 && c.verificationPaused() && w.getCalls == before, w.getCalls)
		must(t, c.state.Leases[bad.Name] != nil && w.runners[bad.Name] != nil && slices.Equal(c.unverifiedRunners, []string{bad.Name}) && w.dispatched == 3, "unverified modified")

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 3)
			c.device.pollNow(0)
			issued := issueLocal(t, c, 0, 1)
			demandN(t, c, 3, 4)
			var pending []*lease
			for _, name := range c.names() {
				if l := c.state.Leases[name]; l.Local == nil {
					pending = append(pending, l)
					noErr(t, c.assigned(name).beginCleanup("success"))
				}
			}
			failure := &apiError{502}
			w.onDeleteSecret = func(_ context.Context, name string) error {
				if name == pending[0].secretName() {
					return failure
				}
				return w.defaultDeleteSecret()
			}
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 4)
			time.Sleep(cleanupRetryDelay)
			synctest.Wait()
			mustInvoke(t, loop, func(ctx context.Context) error {
				must(t, len(c.state.Leases) == 2 && c.state.Leases[pending[0].Name] != nil && c.state.Leases[pending[0].Name].CleanupIntent && c.paused == failure && w.dispatched == 3, c.paused)
				auth, err := c.renewDevice(ctx, issued)
				must(t, err == nil && auth.Continue, "blocked local renewal", err)
				return nil
			})
		})

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 1)
			c.device.pollNow(0)
			issued := issueLocal(t, c, 0, 1)
			mustDemand(t, c, 2)
			c.device.pollNow(1)
			mustDemand(t, c, 3)
			offer := mustOffer(t, c.device, 1)
			for name, l := range c.state.Leases {
				if l.Local == nil {
					noErr(t, c.assigned(name).beginCleanup("success"))
				}
			}
			time.Sleep(offerLifetime)
			var attempts []time.Time
			w.onDeleteSecret = func(context.Context, string) error {
				attempts = append(attempts, time.Now())
				if len(attempts) <= 3 {
					return &apiError{502}
				}
				return w.defaultDeleteSecret()
			}
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			loop.demandObserved, loop.desiredCount = true, 3
			startLoops(t, cancel, []*coordinatorLoop{loop})
			start := time.Now()
			synctest.Wait()
			for range 3 {
				mustLoopDemand(t, loop, 3)
			}
			mustInvoke(t, loop, func(ctx context.Context) error {
				must(t, len(attempts) == 1 && c.state.Leases[offer.Runner] == nil && w.dispatched == 1, attempts)
				auth, err := c.renewDevice(ctx, issued)
				must(t, err == nil && auth.Continue, "issued runner lost auth", err)
				return nil
			})
			time.Sleep(cleanupRetryDelay)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, len(attempts) == 2 && attempts[1].Sub(start) == cleanupRetryDelay, attempts)
				return nil
			})
		})
	})
}
