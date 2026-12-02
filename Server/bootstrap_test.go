package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
)

func TestDemandRefreshAndOfferGuardrails(t *testing.T) {
	t.Run("refreshed_demand_survives_redrives_and_recovers_hosted_intent", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 3)
			mustDemand(t, c, 3)
			finishRun(w.runs[c.state.Leases[c.names()[0]].RunID], "success")
			mustDemand(t, c, 3)
			w.assignedJobs = 1
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 3)
			synctest.Wait()
			mustLoopDemand(t, loop, 3)
			mustInvoke(t, loop, func(context.Context) error {
				must(t, w.dispatched == 2 && len(c.state.Leases) == 1, w.dispatched, len(c.state.Leases))
				return nil
			})
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := newFixture(t)
			w.secretErr = errors.New("response lost")
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, err != nil, "expected error")
			old := singleLease(c.state).Name
			w.secretErr = nil
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, w.demandCalls > 0 && w.dispatched == 1 && c.state.Leases[old] == nil, "cleanup did not schedule fresh demand")
				return nil
			})
		})
	})

	t.Run("full_hosted_queue_skips_refresh_and_timeout_retries_without_poll", func(t *testing.T) {
		c, w, _ := newFixture(t)
		count := maximumAssignments + 1
		mustDemand(t, c, count)
		c.refreshDemand, w.assignedJobs = true, count
		demandN(t, c, 2, count)
		must(t, w.demandCalls == 0 && w.dispatched == 1, w.demandCalls, w.dispatched)

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := newFixture(t)
			c.refreshDemand, w.demandErr = true, context.DeadlineExceeded
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 1)
			time.Sleep(cleanupRetryDelay - time.Millisecond)
			mustInvoke(t, loop, func(context.Context) error {
				must(t, w.demandCalls == 1 && w.dispatched == 0 && c.paused == nil, "retry violated deadline")
				w.demandErr = nil
				return nil
			})
			time.Sleep(time.Millisecond)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, w.demandCalls == 2 && w.dispatched == 1 && c.demandRetryAt.IsZero(), "timer failed to resume")
				return nil
			})
		})
	})

	for _, fresh := range []int{0, 1} {
		t.Run(fmt.Sprintf("expired_offer_rechecks_demand/%d", fresh), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, 2)
				issued, offer := issuedWithSiblingOffer(t, c, 2)
				mustComplete(t, c, issued)
				w.assignedJobs = fresh
				time.Sleep(offerLifetime)
				mustDemand(t, c, 2)
				must(t, w.dispatched == fresh && w.demandCalls > 0 && (c.state.Leases[offer.Runner] != nil) == (fresh == 1), w.dispatched, w.demandCalls)
			})
		})
	}

	for _, acceptFirst := range []bool{false, true} {
		t.Run(fmt.Sprintf("stale_demand_cannot_issue/acceptFirst=%v", acceptFirst), func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issued, offer := issuedWithSiblingOffer(t, c, 2)
			mustComplete(t, c, issued)
			w.assignedJobs = 0
			if !acceptFirst {
				mustDemand(t, c, 2)
				must(t, c.state.Leases[offer.Runner] == nil, "stale offer survived")
			}
			cred, err := c.acceptDevice(t.Context(), requestFor(offer))
			must(t, err != nil && cred == nil, "issued without demand")
		})
	}

	t.Run("accept_deadline_and_interrupted_cleanup_guards", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			c.refreshDemand = true
			w.onGetScaleSet = func(_ context.Context, id int) (*scaleset.RunnerScaleSet, error) {
				time.Sleep(offerLifetime)
				w.demandCalls++
				return &scaleset.RunnerScaleSet{ID: id, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: w.assignedJobs}}, nil
			}
			cred, err := c.acceptDevice(t.Context(), req)
			must(t, err != nil && cred == nil && singleLease(c.state).Local.Phase == localOffered && w.runner == nil, "expired offer registered")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 2)
			issued, offer := issuedWithSiblingOffer(t, c, 2)
			w.lookupErr = &apiError{502}
			must(t, c.completeDevice(t.Context(), issued) != nil && c.state.Leases[issued.Runner].CleanupIntent, "cleanup intent missing")
			w.assignedJobs = 0
			time.Sleep(offerLifetime)
			mustDemand(t, c, 2)
			must(t, w.dispatched == 0 && w.demandCalls > 0 && c.state.Leases[issued.Runner] != nil && offer != nil, "paid fallback bypassed pending cleanup")
		})
	})
}

func TestBootstrapVerificationPausesAndRecovery(t *testing.T) {
	t.Run("honor_latest_status_rate_limit", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, store := multipleFallbackFixture(t, 2)
			demandN(t, c, 2, 2)
			names := c.names()
			firstID := c.state.Leases[names[0]].RunID
			start := time.Now()
			w.onGetRun = func(_ context.Context, id int64) (*workflowRun, error) {
				run, err := w.defaultGetRun(id)
				reset := start.Add(2 * time.Minute)
				if id == firstID {
					reset = start.Add(time.Minute)
				}
				if time.Now().Before(reset) {
					return nil, &rateLimitError{&apiError{http.StatusTooManyRequests}, reset}
				}
				return run, err
			}
			before := w.getCalls
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 2)
			time.Sleep(2*time.Minute - time.Second)
			synctest.Wait()
			mustLoopDemand(t, loop, 2)
			mustInvoke(t, loop, func(context.Context) error {
				if calls := w.getCalls - before; calls != 2 {
					return fmt.Errorf("made %d status requests before the last reset, want 2", calls)
				}
				return nil
			})
			time.Sleep(time.Second)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				if c.paused != nil || w.getCalls != before+4 || w.dispatched != 2 || !slices.Equal(names, c.names()) {
					return errors.New("queue did not resume with both original runs at the provider deadline")
				}
				return nil
			})
			must(t, len(mustLoad(t, store, c.state.Config).Leases) == 2, "retry changed the journal")
		})
	})

	for _, failure := range []error{&apiError{502}, &apiError{429}, context.DeadlineExceeded} {
		for _, slots := range []int{0, 1} {
			t.Run(fmt.Sprintf("transient_during_identity_pause/%s/local=%d", failure, slots), func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					c, w, _ := concurrentFixture(t, slots)
					if slots != 0 {
						issueLocal(t, c, 0, 1)
					}
					mustDemand(t, c, slots+1)
					w.run.ID++
					mustDemand(t, c, slots+1)
					must(t, c.verificationPaused(), "identity pause missing")
					time.Sleep(5 * time.Second)
					w.getErr = failure
					mustDemand(t, c, slots+1)
					must(t, c.verificationPaused(), "transient failure ended recovery")
					w.getErr = nil
					w.run.ID--
					time.Sleep(10 * time.Second)
					mustDemand(t, c, slots+1)
					must(t, c.paused == nil && w.dispatched == 1, "did not resume")
				})
			})
		}
	}

	for _, slots := range []int{0, 1} {
		t.Run(fmt.Sprintf("first_status_outage/local=%d", slots), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := concurrentFixture(t, slots)
				var issued deviceRequest
				if slots != 0 {
					issued = issueLocal(t, c, 0, 1)
				}
				mustDemand(t, c, slots+1)
				w.getErr = &apiError{502}
				mustDemand(t, c, slots+2)
				must(t, c.verificationPaused(), "initial 502 stopped queue")
				w.getErr = nil
				before := w.getCalls
				mustDemand(t, c, slots+1)
				must(t, w.getCalls == before, "bypassed retry deadline")
				must(t, slots == 0 || mustRenew(t, c, issued).Continue, "local sibling lost auth")
				time.Sleep(cleanupRetryDelay)
				mustDemand(t, c, slots+1)
				must(t, c.paused == nil && w.dispatched == 1, "status recovery broke execution")
			})
		})
	}

	t.Run("deadline_shutdown_and_operator_pause_isolation", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := newFixture(t)
			mustDemand(t, c, 1)
			w.onGetRun = func(ctx context.Context, _ int64) (*workflowRun, error) { <-ctx.Done(); return nil, ctx.Err() }
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			_, err := c.HandleDesiredRunnerCount(ctx, 1)
			must(t, err == nil && c.verificationPaused(), err, c.paused)
			w.onGetRun = nil
			time.Sleep(cleanupRetryDelay)
			mustDemand(t, c, 1)
			must(t, c.paused == nil && w.dispatched == 1, c.paused)
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			demandN(t, c, 2, 2)
			for _, run := range w.runs {
				run.ID++
			}
			mustDemand(t, c, 2)
			must(t, c.verificationPaused(), "identity retry not pending")
			pause := c.paused
			time.Sleep(5 * time.Second)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			w.onGetRun = func(_ context.Context, id int64) (*workflowRun, error) {
				run, err := w.defaultGetRun(id)
				cancel()
				return run, err
			}
			_, err := c.HandleDesiredRunnerCount(ctx, 2)
			must(t, onlyCancellation(err) && c.paused == pause && w.dispatched == 2, err)
		})
		c, w, _ := concurrentFixture(t, 1)
		issueLocal(t, c, 0, 1)
		mustDemand(t, c, 2)
		failure := errors.New("operator attention required")
		c.paused = failure
		w.run.ID++
		mustDemand(t, c, 2)
		must(t, c.paused == failure, "operator pause downgraded")
		w.run.ID--
		mustDemand(t, c, 2)
		must(t, c.paused == failure, "operator pause cleared itself")
	})

	t.Run("identity_matching_autonomous_retry_and_recovery_errors", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, store := newFixture(t)
			mustDemand(t, c, 1)
			l := singleLease(c.state)
			w.run.ID++
			must(t, mustDemand(t, c, 1) == 1 && c.paused != nil, c.paused)
			time.Sleep(5 * time.Second)
			mustDemand(t, c, 1)
			must(t, c.paused != nil && w.dispatched == 1 && !c.state.Leases[l.Name].CleanupIntent && w.secret != "" && w.runner != nil, "mismatched ID acted")
			w.run.ID = l.RunID
			finishRun(w.run, "success")
			time.Sleep(10 * time.Second)
			must(t, mustDemand(t, c, 1) == 0 && c.paused == nil && len(mustLoad(t, store, c.state.Config).Leases) == 0 && w.dispatched == 1, "verified cleanup failed")
			must(t, mustDemand(t, c, 1) == 1 && w.dispatched == 2, "fresh demand did not provision")
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 1)
			req := issueLocal(t, c, 0, 1)
			mustDemand(t, c, 2)
			w.run.ID++
			mustDemand(t, c, 2)
			must(t, c.paused != nil, "queue did not pause")
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			loop.demandObserved, loop.desiredCount = true, 2
			mustRouter(t, loop)
			done := make(chan struct{})
			go func() { _ = loop.run(); close(done) }()
			t.Cleanup(func() { cancel(); <-done })
			mustInvoke(t, loop, func(ctx context.Context) error { return c.completeDevice(ctx, req) })
			synctest.Wait()
			var before int
			mustInvoke(t, loop, func(context.Context) error { before = w.getCalls; return nil })
			time.Sleep(cleanupRetryDelay - time.Second)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error { must(t, w.getCalls == before, "tight loop"); return nil })
			time.Sleep(time.Second)
			synctest.Wait()
			select {
			case <-done:
				t.Fatal("queue stopped after last local runner completed")
			default:
			}
			mustInvoke(t, loop, func(context.Context) error {
				must(t, w.getCalls == before+1, "missing autonomous retry")
				w.run.ID--
				w.run.DisplayTitle = "Pending bootstrap metadata"
				return nil
			})
			time.Sleep(2 * cleanupRetryDelay)
			synctest.Wait()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, c.paused == nil && w.dispatched == 1 && len(c.state.Leases) == 1 && !slices.Contains(w.events, "cancel"), "did not resume cleanly")
				return nil
			})
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := newFixture(t)
			mustDemand(t, c, 1)
			w.run.ID++
			mustDemand(t, c, 1)
			must(t, c.verificationPaused(), "missing pause")
			w.run.ID--
			finishRun(w.run, "success")
			time.Sleep(5 * time.Second)
			failure := errors.New("disk sync failed")
			c.save = func(*state) error { return failure }
			_, err := c.HandleDesiredRunnerCount(t.Context(), 0)
			must(t, isJournalWrite(err) && errors.Is(err, failure) && len(c.state.Leases) == 1, err)
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := concurrentFixture(t, 1)
			req := issueLocal(t, c, 0, 1)
			mustDemand(t, c, 2)
			w.run.ID++
			mustDemand(t, c, 2)
			w.run.ID--
			finishRun(w.run, "failure")
			time.Sleep(5 * time.Second)
			mustDemand(t, c, 2)
			must(t, c.paused == nil && c.hostedBackoffActive(), "did not enter hosted-only backoff")
			mustComplete(t, c, req)
			mustDemand(t, c, 2)
			must(t, c.hostedBackoffActive() && w.dispatched == 1, "hosted backoff failed")
		})
	})
}

func TestBootstrapLookupsAndConcurrency(t *testing.T) {
	for _, pendingKind := range []string{"registered", "expired-local-offer"} {
		for _, pendingFirst := range []bool{false, true} {
			t.Run(fmt.Sprintf("restart_mismatch/%s/pending_first=%t", pendingKind, pendingFirst), func(t *testing.T) {
				c, w, store := multipleFallbackFixture(t, 3)
				c.device.pollNow(0)
				issued := issueLocal(t, c, 0, 1)
				hostedName, pendingName := "yieldd-bootstrap-00000000-0000-0000-0000-000000000001", "yieldd-bootstrap-00000000-0000-0000-0000-000000000002"
				if pendingFirst {
					hostedName, pendingName = pendingName, hostedName
				}
				hosted := &assignment{coordinator: c}
				noErr(t, hosted.replace(&lease{Name: hostedName, Created: time.Now().UTC()}))
				reg, err := hosted.generateRegistration(t.Context())
				noErr(t, err)
				next := *hosted.lease
				next.DispatchIntent, next.RunnerID, next.RunID = true, reg.Runner.ID, 101
				noErr(t, hosted.replace(&next))
				w.onGetRun = testAPI(t, func(resp http.ResponseWriter, _ *http.Request) {
					fmt.Fprint(resp, `{"id":101,"path":".github/workflows/other.yml","status":"completed","conclusion":"success"}`)
				}).getRun
				pending := &assignment{coordinator: c}
				l := &lease{Name: pendingName, Created: time.Now().UTC()}
				if pendingKind == "expired-local-offer" {
					l.Local = &localLease{DeviceID: testDevice, Slot: 1, Phase: localOffered, Expires: time.Now().UTC().Add(-time.Second)}
				}
				noErr(t, pending.replace(l))
				if pendingKind == "registered" {
					_, err := pending.generateRegistration(t.Context())
					noErr(t, err)
				}
				c.state, c.device = mustLoad(t, store, c.state.Config), newDeviceQueue(nil)
				noErr(t, c.device.restore(c.state))
				before := len(w.events)
				mustDemand(t, c, 3)
				must(t, c.verificationPaused(), "missing verification pause")
				for _, ev := range w.events[before:] {
					must(t, ev != "register" && ev != "secret" && ev != "dispatch" && ev != "cancel", "sibling provisioned", w.events[before:])
				}
				hl := c.state.Leases[hostedName]
				must(t, w.dispatched == 0 && c.state.Leases[pendingName] == nil && w.runners[pendingName] == nil && hl != nil && !hl.CleanupIntent && hl.RunID == 101, "mismatch state corrupted")
				must(t, mustRenew(t, c, issued).Continue, "revoked local sibling")
				mustComplete(t, c, issued)
				must(t, c.state.Leases[issued.Runner] == nil, "local sibling stuck")
			})
		}
	}

	t.Run("permanent_read_and_missing_with_timeout", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 3)
			mustDemand(t, c, 1)
			c.device.pollNow(0)
			mustDemand(t, c, 2)
			w.onGetRun = func(context.Context, int64) (*workflowRun, error) { return nil, errors.New("invalid status document") }
			time.Sleep(offerLifetime)
			_, err := c.HandleDesiredRunnerCount(t.Context(), 2)
			must(t, err != nil && w.dispatched == 1 && !c.verificationPaused(), err)
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			demandN(t, c, 2, 2)
			missing := c.state.Leases[c.names()[0]].RunID
			w.onGetRun = func(ctx context.Context, id int64) (*workflowRun, error) {
				if id == missing {
					return nil, &missingWorkflowRun{id}
				}
				<-ctx.Done()
				return nil, ctx.Err()
			}
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			_, err := c.HandleDesiredRunnerCount(ctx, 2)
			must(t, err == nil && c.verificationPaused(), err, c.paused)
			w.onGetRun = nil
			time.Sleep(cleanupRetryDelay)
			mustDemand(t, c, 2)
			must(t, c.paused == nil && w.dispatched == 2, c.paused)
		})
	})

	for _, failure := range []error{&apiError{429}, &apiError{502}, context.DeadlineExceeded} {
		for _, local := range []bool{false, true} {
			t.Run(fmt.Sprintf("mixed_identity_transient/%s/local=%t", failure, local), func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					c, w, _ := multipleFallbackFixture(t, 2)
					count := 2
					if local {
						c.device.pollNow(0)
						issueLocal(t, c, 0, 1)
						count++
					}
					demandN(t, c, 2, count)
					var hosted []*lease
					for _, name := range c.names() {
						if l := c.state.Leases[name]; l.Local == nil {
							hosted = append(hosted, l)
						}
					}
					w.runs[hosted[0].RunID].ID++
					w.onGetRun = func(_ context.Context, id int64) (*workflowRun, error) {
						if id == hosted[1].RunID {
							return nil, failure
						}
						return w.defaultGetRun(id)
					}
					mustDemand(t, c, count)
					must(t, c.verificationPaused(), "mixed failures stopped recovery")
					w.onGetRun = nil
					w.runs[hosted[0].RunID].ID--
					time.Sleep(5 * time.Second)
					mustDemand(t, c, count)
					must(t, c.paused == nil && w.dispatched == 2 && !slices.Contains(w.events, "cancel"), "did not resume")
				})
			})
		}
	}

	for _, limit := range []int{3, maximumAssignments} {
		t.Run(fmt.Sprintf("slow_lookups_concurrent/%d", limit), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _ := multipleFallbackFixture(t, limit)
				demandN(t, c, limit, limit)
				w.onGetRun = func(ctx context.Context, id int64) (*workflowRun, error) {
					select {
					case <-ctx.Done():
						return nil, ctx.Err()
					case <-time.After(25 * time.Second):
						return w.defaultGetRun(id)
					}
				}
				loop, _ := startLoop(t, c)
				before, started := w.getCalls, time.Now()
				must(t, mustLoopDemand(t, loop, limit) == limit && time.Since(started) == 25*time.Second, time.Since(started))
				mustInvoke(t, loop, func(context.Context) error {
					must(t, c.paused == nil && w.dispatched == limit && len(c.state.Leases) == limit && w.getCalls == before+limit, c.paused)
					return nil
				})
			})
		})
	}

	t.Run("shutdown_waits_and_http_requests_overlap", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			demandN(t, c, 2, 2)
			events := slices.Clone(w.events)
			started, returned := make(chan int64, 2), make(chan int64, 2)
			w.onGetRun = func(ctx context.Context, id int64) (*workflowRun, error) {
				started <- id
				<-ctx.Done()
				returned <- id
				return nil, ctx.Err()
			}
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			mustRouter(t, loop)
			startLoops(t, cancel, []*coordinatorLoop{loop})
			result := make(chan error, 1)
			go func() { _, err := loop.HandleDesiredRunnerCount(t.Context(), 2); result <- err }()
			for range 2 {
				<-started
			}
			cancel()
			must(t, onlyCancellation(<-result), "expected cancellation")
			for range 2 {
				select {
				case <-returned:
				default:
					t.Fatal("returned before lookups stopped")
				}
			}
			must(t, c.paused == nil && len(c.state.Leases) == 2 && w.dispatched == 2 && slices.Equal(w.events, events), "cancelled reads altered state")
		})
		c, w, _ := multipleFallbackFixture(t, 3)
		demandN(t, c, 3, 3)
		started, release := make(chan int64, 3), make(chan struct{}, 3)
		server := httptest.NewServer(http.HandlerFunc(func(resp http.ResponseWriter, r *http.Request) {
			id, err := strconv.ParseInt(strings.TrimPrefix(r.URL.Path, "/repos/example/infrastructure/actions/runs/"), 10, 64)
			if err != nil || r.Method != http.MethodGet || w.runs[id] == nil {
				resp.WriteHeader(http.StatusBadRequest)
				return
			}
			started <- id
			select {
			case <-release:
				_ = json.NewEncoder(resp).Encode(w.runs[id])
			case <-r.Context().Done():
			}
		}))
		t.Cleanup(server.Close)
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		api := &githubAPI{base: server.URL, infrastructure: testConfig.Infrastructure, client: server.Client()}
		w.onGetRun, w.onFindRun = api.getRun, api.findRun
		result, finished := make(chan error, 1), make(chan struct{})
		go func() { defer close(finished); _, err := c.HandleDesiredRunnerCount(ctx, 3); result <- err }()
		t.Cleanup(func() { cancel(); <-finished })
		seen := make(map[int64]bool)
		for range 3 {
			select {
			case id := <-started:
				seen[id] = true
			case <-ctx.Done():
				t.Fatal("status requests did not overlap")
			}
		}
		for range 3 {
			release <- struct{}{}
		}
		must(t, <-result == nil && len(seen) == 3 && c.paused == nil && len(c.state.Leases) == 3 && w.dispatched == 3, seen, c.paused)
	})
}

func TestBootstrapIdentityAndRetryBackoff(t *testing.T) {
	t.Run("diagnostics_metadata_lag_and_cancellation", func(t *testing.T) {
		l := &lease{Name: "yieldd-bootstrap-00000000-0000-4000-8000-000000000001", RunID: 99}
		otherTitle := "Bootstrap yieldd-bootstrap-00000000-0000-4000-8000-000000000002"
		for _, tc := range []struct {
			run  *workflowRun
			want string
		}{
			{nil, "observed_run=0 status=missing title=missing"},
			{&workflowRun{ID: 100, Status: "completed", DisplayTitle: otherTitle}, "observed_run=100 status=completed title=" + otherTitle},
			{&workflowRun{ID: 100, Status: "secret-status\nforged log", DisplayTitle: "private-token\nforged log"}, "observed_run=100 status=unexpected title=unexpected"},
			{&workflowRun{ID: 100, Status: "queued", DisplayTitle: "Bootstrap ghp_secret_token"}, "observed_run=100 status=queued title=unexpected"},
			{&workflowRun{ID: 99, Status: "action_required"}, "observed_run=99 status=action_required title=missing"},
		} {
			err := identityMismatch(l, tc.run)
			want := fmt.Sprintf("%s: runner=%s expected_run=99 %s", bootstrapIdentityMismatch, l.Name, tc.want)
			mustf(t, errors.Is(err, bootstrapIdentityMismatch) && err.Error() == want, "got %q want %q", err, want)
		}
		synctest.Test(t, func(t *testing.T) {
			c, w, store := newFixture(t)
			mustDemand(t, c, 1)
			w.run.DisplayTitle = "Pending bootstrap metadata"
			start := time.Now()
			demandN(t, c, 3, 1)
			must(t, c.paused == nil && w.dispatched == 1 && w.getCalls == 3 && time.Since(start) == 0, "metadata lag delayed queue")
			time.Sleep(time.Hour)
			mustDemand(t, c, 1)
			finishRun(w.run, "success")
			mustDemand(t, c, 0)
			must(t, len(mustLoad(t, store, c.state.Config).Leases) == 0 && w.runner == nil && w.secret == "" && w.dispatched == 1, "completed bootstrap did not clean up")
		})
		c, w, _ := newFixture(t)
		mustDemand(t, c, 1)
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		_, err := c.HandleDesiredRunnerCount(ctx, 1)
		must(t, errors.Is(err, context.Canceled) && w.getCalls == 0 && w.dispatched == 1, err)
	})

	for _, recoverOnly := range []bool{false, true} {
		t.Run(fmt.Sprintf("identity_required_and_startup_failure/recover=%v", recoverOnly), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, store := newFixture(t)
				mustDemand(t, c, 1)
				if !recoverOnly {
					finishRun(w.run, "success")
				}
				w.run.ID++
				start := time.Now()
				_, err := c.assigned(singleLease(c.state).Name).reconcile(t.Context(), recoverOnly)
				must(t, errors.Is(err, bootstrapIdentityMismatch), err)
				must(t, len(mustLoad(t, store, c.state.Config).Leases) == 1 && w.runner != nil && w.secret != "" && time.Since(start) == 0 && w.getCalls == 1 && w.findCalls == 0 && !slices.Contains(w.events, "cancel") && !singleLease(c.state).CleanupIntent, "unverified run acted")
			})
			c, w, store := newFixture(t)
			w.dispatchErr = errors.New("dispatch response lost")
			_, err := c.HandleDesiredRunnerCount(t.Context(), 1)
			must(t, errors.Is(err, w.dispatchErr), err)
			c.state = mustLoad(t, store, testConfig)
			w.run.DisplayTitle = "Runner bootstrap prototype"
			finishRun(w.run, "startup_failure")
			done, err := c.reconcile(t.Context(), recoverOnly)
			must(t, !done && err != nil && strings.Contains(err.Error(), "still unconfirmed") && !errors.Is(err, bootstrapIdentityMismatch), done, err)
			l := singleLease(mustLoad(t, store, testConfig))
			must(t, l != nil && l.RunID == 0 && l.DispatchIntent && !l.CleanupIntent && w.runner != nil && w.secret != "" && !slices.Contains(w.events, "cancel") && w.dispatched == 1 && w.findCalls == 1 && w.getCalls == 0, "unconfirmed dispatch mishandled")
		})
	}

	t.Run("backoff_caps_resets_and_reports_persistent_failures", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 3)
			demandN(t, c, 3, 3)
			for _, run := range w.runs {
				run.ID++
			}
			lookups := w.getCalls + 3
			loop, _ := startLoop(t, c)
			mustLoopDemand(t, loop, 3)
			assertLookups := func() {
				t.Helper()
				mustInvoke(t, loop, func(context.Context) error {
					mustf(t, w.getCalls == lookups, "lookups=%d want=%d", w.getCalls, lookups)
					return nil
				})
			}
			for _, sec := range []time.Duration{5, 10, 20, 40, 60, 60} {
				time.Sleep(sec*time.Second - time.Second)
				synctest.Wait()
				mustLoopDemand(t, loop, 3)
				mustInvoke(t, loop, func(context.Context) error { c.device.redrive(c.state.Owner); return nil })
				synctest.Wait()
				assertLookups()
				time.Sleep(time.Second)
				synctest.Wait()
				lookups += 3
				assertLookups()
			}
			mustInvoke(t, loop, func(context.Context) error {
				for _, run := range w.runs {
					run.ID--
				}
				return nil
			})
			time.Sleep(time.Minute)
			synctest.Wait()
			lookups += 3
			assertLookups()
			mustInvoke(t, loop, func(context.Context) error {
				must(t, c.paused == nil && c.verificationRetryDelay == 0 && c.verificationRetryAt.IsZero(), "backoff not reset")
				for _, run := range w.runs {
					run.ID++
				}
				return nil
			})
			mustLoopDemand(t, loop, 3)
			lookups += 3
			time.Sleep(4 * time.Second)
			synctest.Wait()
			assertLookups()
			time.Sleep(time.Second)
			synctest.Wait()
			lookups += 3
			assertLookups()
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 2)
			var logs bytes.Buffer
			c.logger = slog.New(slog.NewTextHandler(&logs, nil))
			demandN(t, c, 2, 2)
			names := c.names()
			for _, run := range w.runs {
				run.ID++
			}
			mustDemand(t, c, 2)
			must(t, slices.Equal(c.unverifiedRunners, names), c.unverifiedRunners)
			w.runs[c.state.Leases[names[0]].RunID].ID--
			time.Sleep(5 * time.Second)
			mustDemand(t, c, 2)
			must(t, slices.Equal(c.unverifiedRunners, names[1:]), c.unverifiedRunners)
			warnings := strings.Count(logs.String(), "level=WARN")
			must(t, warnings == 2 && strings.Contains(logs.String(), "runners=["+names[1]+"]"), logs.String())
			for _, delay := range []time.Duration{10, 20, 40, 60, 60} {
				time.Sleep(delay * time.Second)
				mustDemand(t, c, 2)
			}
			must(t, strings.Count(logs.String(), "level=WARN") == warnings+3, "persistent failure became silent")
		})
	})
}
