package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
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

func TestDeviceRouterSchedulingAndIsolation(t *testing.T) {
	t.Run("local_only_cleanup_retries_and_fifo_priority", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, false)
			local := loops[0]
			mustInvoke(t, local, func(context.Context) error {
				local.worker.state.Config.LocalOnly, local.worker.state.Config.Fallback = true, ""
				worlds[0].generateErr = io.ErrUnexpectedEOF
				worlds[0].lookupErr = context.DeadlineExceeded
				return nil
			})
			router.queue.pollNow(0)
			mustLoopDemand(t, local, 1)
			req := requestFor(mustOffer(t, router.queue, 0))
			must(t, requestDevice(router.deviceHandler(testToken), "accept", req).Code == http.StatusServiceUnavailable, "expected interrupted registration")
			time.Sleep(registrationLifetime)
			synctest.Wait()
			must(t, singleLease(local.worker.state) != nil && singleLease(local.worker.state).CleanupIntent && router.queue.slots[0].owner == local.worker.state.Owner, "failed cleanup lost slot")
			must(t, mustLoopDemand(t, loops[1], 1) == 1 && worlds[1].dispatched == 1, "app fallback blocked")
			time.Sleep(cleanupRetryDelay - time.Second)
			mustInvoke(t, local, func(context.Context) error {
				worlds[0].lookupErr = nil
				must(t, singleLease(local.worker.state) != nil, "cleanup ran early")
				return nil
			})
			time.Sleep(time.Second)
			synctest.Wait()
			must(t, singleLease(local.worker.state) == nil && router.queue.slots[0].owner == "", "cleanup did not retry")
			router.queue.pollNow(0)
			synctest.Wait()
			offer := router.queue.pollNow(0)
			must(t, offer != nil && offer.Owner == local.worker.state.Owner, "local-only demand not requeued", offer)
		})

		local, _, _ := newFixture(t)
		app, world, _ := newFixture(t)
		q := newDeviceQueue(nil)
		local.device, app.device = q, q
		local.state.Config.DeviceID, app.state.Config.DeviceID = testDevice, testDevice
		local.state.Config.LocalOnly, local.state.Config.Fallback = true, ""
		must(t, mustDemand(t, local, 1) == 0, "unexpected offer")
		q.pollNow(0)
		must(t, mustDemand(t, app, 1) == 1 && world.dispatched == 1 && slices.Equal(q.waiting, []string{local.state.Owner}), "fallback stole waiting capacity")
		must(t, mustDemand(t, local, 1) == 1 && singleLease(local.state).Local != nil, "waiting queue starved")
	})

	t.Run("repositories_share_slot_and_fifo_local_only_queues", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, false)
			router.queue.pollNow(0)
			for _, loop := range loops {
				must(t, mustLoopDemand(t, loop, 1) == 1, "expected 1")
			}
			synctest.Wait()
			must(t, singleLease(loops[0].worker.state).Local != nil && worlds[0].dispatched == 0 && worlds[1].dispatched == 1, "capacity duplicated or fallback lost")
			handler := router.deviceHandler(testToken)
			out := requestDevice(handler, "poll", deviceRequest{DeviceID: testDevice})
			var offer deviceOffer
			must(t, out.Code == 200 && json.Unmarshal(out.Body.Bytes(), &offer) == nil && offer.Repository == "example/a", out.Code, out.Body)
			req := deviceRequest{DeviceID: testDevice, Owner: offer.Owner, Runner: offer.Runner}
			must(t, requestDevice(handler, "accept", req).Code == 200, "accept failed")
			wrong := req
			wrong.Owner = loops[1].worker.state.Owner
			must(t, requestDevice(handler, "accept", wrong).Code == 410, "wrong owner accepted")
			out = requestDevice(handler, "renew", wrong)
			must(t, out.Code == 200 && strings.Contains(out.Body.String(), `"continue":false`), out.Code, out.Body)
			must(t, requestDevice(handler, "complete", wrong).Code == 200 && requestDevice(handler, "complete", req).Code == 200, "complete failed")
			synctest.Wait()
			must(t, worlds[0].runner == nil && singleLease(loops[0].worker.state) == nil && worlds[1].runner != nil && singleLease(loops[1].worker.state) != nil, "cleanup crossed repos")
			must(t, requestDevice(handler, "complete", req).Code == 200, "complete not idempotent")
			req.Owner = "unknown"
			must(t, requestDevice(handler, "complete", req).Code == 409, "unknown owner accepted")
		})
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, true)
			for _, loop := range loops {
				must(t, mustLoopDemand(t, loop, 1) == 0, "expected 0")
			}
			synctest.Wait()
			router.queue.pollNow(0)
			synctest.Wait()
			offer := mustOffer(t, router.queue, 0)
			must(t, offer.Repository == "example/a", "wrong FIFO head", offer)
			handler := router.deviceHandler(testToken)
			req := deviceRequest{DeviceID: testDevice, Owner: offer.Owner, Runner: offer.Runner}
			must(t, requestDevice(handler, "accept", req).Code == 200 && requestDevice(handler, "complete", req).Code == 200, "accept/complete failed")
			mustLoopDemand(t, loops[0], 1)
			router.queue.pollNow(0)
			synctest.Wait()
			must(t, mustOffer(t, router.queue, 0).Repository == "example/b", "waiting repo starved")
			for _, w := range worlds {
				must(t, w.dispatched == 0 && w.secret == "", "local-only used infrastructure")
			}
		})
		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, true)
			router.queue.pollNow(0)
			mustLoopDemand(t, loops[0], 1)
			mustLoopDemand(t, loops[1], 1)
			time.Sleep(offerLifetime)
			synctest.Wait()
			for _, w := range worlds {
				must(t, len(w.events) == 0, w.events)
			}
			router.queue.pollNow(0)
			synctest.Wait()
			must(t, mustOffer(t, router.queue, 0).Repository == "example/b", "expired queue did not yield")
		})
		synctest.Test(t, func(t *testing.T) {
			router, loops, _ := routerFixture(t, true)
			mustLoopDemand(t, loops[0], 1)
			mustLoopDemand(t, loops[1], 1)
			mustLoopDemand(t, loops[0], 0)
			router.queue.pollNow(0)
			synctest.Wait()
			must(t, mustOffer(t, router.queue, 0).Repository == "example/b", "cancelled demand kept FIFO slot")
		})
	})

	for _, failure := range []string{"unaccepted", "registration", "issuance"} {
		for _, demand := range []int{0, 1} {
			t.Run(fmt.Sprintf("restored_expired_local_only/%s/demand=%d", failure, demand), func(t *testing.T) {
				synctest.Test(t, func(t *testing.T) {
					c, w, store, req := localFixture(t)
					c.state.Config.LocalOnly, c.state.Config.Fallback = true, ""
					noErr(t, c.save(c.state))
					var wantEvents []string
					switch failure {
					case "registration":
						w.generateErr, wantEvents = io.ErrUnexpectedEOF, []string{"register"}
					case "issuance":
						c.save = func(s *state) error {
							if singleLease(s) != nil && singleLease(s).Local.Phase == localIssued {
								return io.ErrUnexpectedEOF
							}
							return store.save(s)
						}
						wantEvents = []string{"register", "remove-runner"}
					}
					if failure != "unaccepted" {
						cred, err := c.acceptDevice(t.Context(), req)
						must(t, err != nil && cred == nil && singleLease(c.state).Local.Phase == localAccepted, err)
						c.save, w.generateErr = store.save, nil
					}
					time.Sleep(time.Until(singleLease(c.state).Local.Expires) + time.Second)
					c.state = mustLoad(t, store, c.state.Config)
					loop, router := startLoop(t, c)
					mustLoopDemand(t, loop, demand)
					must(t, singleLease(mustLoad(t, store, c.state.Config)) == nil && w.runner == nil, "expired assignment not cleaned")
					router.queue.pollNow(0)
					synctest.Wait()
					offer := router.queue.pollNow(0)
					must(t, (offer != nil) == (demand > 0) && slices.Equal(w.events, wantEvents) && (offer == nil || offer.Runner != req.Runner), offer, w.events)
				})
			})
		}
	}

	t.Run("local_only_guards_slow_hosted_and_concurrent_admission", func(t *testing.T) {
		c, w, _, req := localFixture(t)
		c.state.Config.LocalOnly, c.state.Config.Fallback = true, ""
		mustAccept(t, c, req)
		noErr(t, c.assigned(singleLease(c.state).Name).beginCleanup(""))
		must(t, mustDemand(t, c, 1) == 0 && singleLease(c.state) == nil && w.runner == nil && c.device.pollNow(0) == nil && len(c.device.waiting) == 0, "requeued stale demand")

		c2, w2, store2 := newFixture(t)
		c2.state.Config.DeviceID, c2.state.Config.LocalOnly, c2.state.Config.Fallback = testDevice, true, ""
		c2.state.Leases = map[string]*lease{fixtureRunner: {Name: fixtureRunner, Created: time.Now().UTC()}}
		noErr(t, c2.save(c2.state))
		_, err := store2.load(c2.state.Config)
		must(t, err != nil, "hosted state loaded into local-only")
		must(t, c2.assigned(singleLease(c2.state).Name).provisionHosted(t.Context()) != nil && len(w2.events) == 0, "local-only fallback attempted")

		synctest.Test(t, func(t *testing.T) {
			router, loops, worlds := routerFixture(t, false)
			started, release := make(chan struct{}), make(chan struct{})
			worlds[0].afterSecret = func() { close(started); <-release }
			provisioned := make(chan error, 1)
			go func() { _, err := loops[0].HandleDesiredRunnerCount(t.Context(), 1); provisioned <- err }()
			<-started
			router.queue.pollNow(0)
			mustLoopDemand(t, loops[1], 1)
			offer, err := router.poll(t.Context(), deviceRequest{DeviceID: testDevice})
			close(release)
			must(t, err == nil && offer != nil && offer.Repository == "example/b", offer, err)
			noErr(t, <-provisioned)
		})

		c3, _, store3, req3 := localFixture(t)
		mustAccept(t, c3, req3)
		saved := mustLoad(t, store3, c3.state.Config)
		q := newDeviceQueue(nil)
		noErr(t, q.restore(saved))
		q.pollNow(0)
		_, ok := q.claim("another", "other")
		must(t, !ok, "issued assignment lost local hold")
		other := *saved
		other.Owner = testDevice
		must(t, q.restore(&other) != nil, "overlapping assignments accepted")
		c3.device, c3.state = q, saved
		mustComplete(t, c3, req3)
		q.pollNow(0)
		_, ok = q.claim("another", "other")
		must(t, ok, "completed assignment kept local hold")

		c4, w4, _ := newFixture(t)
		c4.state.Config.DeviceID = testDevice
		c4.device.pollNow(0)
		c4.save = func(*state) error { return io.ErrUnexpectedEOF }
		_, err = c4.HandleDesiredRunnerCount(t.Context(), 1)
		must(t, err != nil && c4.device.pollNow(0) == nil, "uncommitted offer exposed")
		_, ok = c4.device.claim("another", "other")
		must(t, !ok && len(w4.events) == 0, "uncertain save released capacity")

		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		var loops []*coordinatorLoop
		var worlds []*fakeWorld
		for _, repo := range []string{"example/a", "example/b", "example/c", "example/d"} {
			wkr, wld, _ := newFixture(t)
			wkr.state.Config.Repository, wkr.state.Config.DeviceID = repo, testDevice
			loops, worlds = append(loops, newCoordinatorLoop(ctx, wkr)), append(worlds, wld)
		}
		router := mustRouter(t, loops...)
		startLoops(t, cancel, loops)
		router.queue.pollNow(0)
		start, results := make(chan struct{}), make(chan error, len(loops))
		for _, loop := range loops {
			go func() { <-start; _, err := loop.HandleDesiredRunnerCount(ctx, 1); results <- err }()
		}
		close(start)
		for range loops {
			noErr(t, <-results)
		}
		localCount, fallbackCount := 0, 0
		for i, loop := range loops {
			mustInvoke(t, loop, func(context.Context) error {
				if singleLease(loop.worker.state).Local != nil {
					localCount++
				}
				fallbackCount += worlds[i].dispatched
				return nil
			})
		}
		must(t, localCount == 1 && fallbackCount == 3, localCount, fallbackCount)
	})
}

func TestDeviceHTTPProtocolAndDrain(t *testing.T) {
	t.Run("completion_returns_the_workers_recorded_workflow_run", func(t *testing.T) {
		for _, busy := range []bool{false, true} {
			c, w, store, req := localFixture(t)
			mustAccept(t, c, req)
			mustJobCompleted(t, c, req.Runner, c.state.Leases[req.Runner].RunnerID, 54321, "success")
			c.state = mustLoad(t, store, c.state.Config)
			w.busy = busy
			_, router := startLoop(t, c)
			handler := router.deviceHandler(testToken)

			other := req
			other.Slot++
			denied := requestDevice(handler, "renew", other)
			must(t, denied.Code == 200 && strings.TrimSpace(denied.Body.String()) == `{"continue":false}`, denied)
			wrongDevice, wrongOwner, absent := req, req, req
			wrongDevice.DeviceID, wrongOwner.Owner, absent.Runner = "different", "unknown", fixtureRunner
			for _, wrong := range []deviceRequest{other, wrongDevice, wrongOwner} {
				out := requestDevice(handler, "complete", wrong)
				must(t, out.Code == 409 && !strings.Contains(out.Body.String(), "54321"), out)
			}
			missing := requestDevice(handler, "complete", absent)
			must(t, missing.Code == 200 && strings.TrimSpace(missing.Body.String()) == "{}", missing)

			const metadata = `{"workflow_run_id":54321}`
			out := requestDevice(handler, "complete", req)
			must(t, out.Code == 200 && strings.TrimSpace(out.Body.String()) == metadata, out)
			want := "{}"
			if busy {
				want = metadata
			}
			replay := requestDevice(handler, "complete", req)
			must(t, replay.Code == 200 && strings.TrimSpace(replay.Body.String()) == want, replay)
		}
	})

	t.Run("validation_shutdown_and_job_result", func(t *testing.T) {
		c, _, _, req := localFixture(t)
		var logs bytes.Buffer
		c.logger = slog.New(slog.NewTextHandler(&logs, nil))
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		handler := deviceHandlerFor(t, newCoordinatorLoop(ctx, c), testToken)
		body, _ := json.Marshal(req)
		for _, tc := range []struct {
			method, path, body string
			status             int
		}{
			{"GET", "/v1/poll", "", 405}, {"POST", "/v1/bogus", "", 404},
			{"POST", "/v1/bogus", string(body), 404}, {"POST", "/v1/poll", string(body), 503},
		} {
			r := httptest.NewRequest(tc.method, tc.path, strings.NewReader(tc.body)).WithContext(ctx)
			r.Header.Set("Authorization", "Bearer "+testToken)
			out := httptest.NewRecorder()
			handler.ServeHTTP(out, r)
			must(t, out.Code == tc.status && (out.Code != 405 || out.Header().Get("Allow") == "POST"), out.Code, tc.status)
		}
		must(t, logs.Len() == 0, "shutdown logged as failure", logs.String())
	})

	t.Run("drain_delivers_credential_and_long_poll_stops_on_base_cancel", func(t *testing.T) {
		c, _, _, req := localFixture(t)
		ctx, cancel := context.WithCancel(t.Context())
		loop := newCoordinatorLoop(ctx, c)
		startLoops(t, cancel, []*coordinatorLoop{loop})
		issued, release, stopping := make(chan struct{}), make(chan struct{}), make(chan struct{})
		handler := deviceHandlerFor(t, loop, testToken)
		server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			handler.ServeHTTP(w, r)
			close(issued)
			<-release
		}))
		server.Config.BaseContext = func(net.Listener) context.Context { return ctx }
		server.Config.RegisterOnShutdown(func() { close(stopping) })
		server.Start()
		defer server.Close()
		body, _ := json.Marshal(req)
		httpReq, _ := http.NewRequestWithContext(t.Context(), "POST", server.URL+"/v1/accept", bytes.NewReader(body))
		httpReq.Header.Set("Authorization", "Bearer "+testToken)
		respCh := make(chan error, 1)
		go func() {
			res, err := (&http.Client{Timeout: 5 * time.Second}).Do(httpReq)
			if err == nil {
				defer res.Body.Close()
				var val deviceCredential
				if err = json.NewDecoder(io.LimitReader(res.Body, 4096)).Decode(&val); err == nil && val.JIT != "private-jit" {
					err = io.ErrUnexpectedEOF
				}
			}
			respCh <- err
		}()
		select {
		case <-issued:
		case <-time.After(5 * time.Second):
			close(release)
			t.Fatal("acceptance did not finish")
		}
		cancel()
		drained := make(chan error, 1)
		go func() { drained <- drainDeviceHTTP(server.Config) }()
		<-stopping
		select {
		case err := <-drained:
			close(release)
			t.Fatal("drain did not await handler", err)
		default:
		}
		close(release)
		noErr(t, <-drained)
		noErr(t, <-respCh)

		c2, _, _ := newFixture(t)
		c2.state.Config.DeviceID = testDevice
		ctx2, cancel2 := context.WithCancel(t.Context())
		defer cancel2()
		entered := make(chan struct{})
		h2 := deviceHandlerFor(t, newCoordinatorLoop(ctx2, c2), testToken)
		s2 := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { close(entered); h2.ServeHTTP(w, r) }))
		s2.Config.BaseContext = func(net.Listener) context.Context { return ctx2 }
		s2.Start()
		defer s2.Close()
		r2, _ := http.NewRequestWithContext(t.Context(), "POST", s2.URL+"/v1/poll", strings.NewReader(`{"device_id":"`+testDevice+`"}`))
		r2.Header.Set("Authorization", "Bearer "+testToken)
		statusCh := make(chan int, 1)
		go func() {
			res, err := (&http.Client{Timeout: 2 * time.Second}).Do(r2)
			if err != nil {
				statusCh <- 0
				return
			}
			res.Body.Close()
			statusCh <- res.StatusCode
		}()
		select {
		case <-entered:
		case <-time.After(5 * time.Second):
			cancel2()
			t.Fatal("poll did not reach server")
		}
		cancel2()
		must(t, <-statusCh == http.StatusServiceUnavailable, "expected 503")
	})

	for _, wake := range []bool{false, true} {
		t.Run("long_poll/"+map[bool]string{false: "timeout", true: "wakeup"}[wake], func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, _, _ := newFixture(t)
				c.state.Config.DeviceID = testDevice
				loop, _ := startLoop(t, c)
				handler := deviceHandlerFor(t, loop, testToken)
				poll := func(dev string) *httptest.ResponseRecorder {
					return requestDevice(handler, "poll", deviceRequest{DeviceID: dev})
				}
				out := make(chan *httptest.ResponseRecorder, 1)
				go func() { out <- poll(testDevice) }()
				synctest.Wait()
				must(t, poll(testDevice).Code == 409, "duplicate poll accepted")
				if wake {
					mustLoopDemand(t, loop, 1)
				} else {
					time.Sleep(20 * time.Second)
				}
				got := <-out
				must(t, ((wake && got.Code == 200) || (!wake && got.Code == 204 && got.Header().Get("Content-Type") == "")) && poll("wrong").Code == 403, got.Code, got.Header())
			})
		})
	}

	for _, phase := range []localPhase{localAccepted, localIssued} {
		t.Run("journal_error_stops_queue/"+string(phase), func(t *testing.T) {
			c, _, store, req := localFixture(t)
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			loop := newCoordinatorLoop(ctx, c)
			h := deviceHandlerFor(t, loop, testToken)
			failure := errors.New("directory sync failed after rename")
			c.save = func(s *state) error {
				if err := store.save(s); err != nil {
					return err
				}
				if s.Leases[req.Runner].Local.Phase == phase {
					return failure
				}
				return nil
			}
			done := make(chan error, 1)
			go func() { done <- loop.run() }()
			body, _ := json.Marshal(req)
			r := httptest.NewRequest("POST", "/v1/accept", bytes.NewReader(body)).WithContext(ctx)
			r.Header.Set("Authorization", "Bearer "+testToken)
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			must(t, w.Code == 503, w.Code)
			select {
			case err := <-done:
				must(t, errors.Is(err, failure), err)
			case <-ctx.Done():
				t.Fatal("queue continued after uncertain publication")
			}
			saved := mustLoad(t, store, c.state.Config)
			must(t, saved.Leases[req.Runner].Local.Phase == phase, saved)
			if phase == localIssued {
				must(t, saved.Leases[req.Runner].RunnerID != 0 && !strings.Contains(w.Body.String(), "private-jit"), "obligation lost or credential disclosed")
				c.state, c.save = saved, store.save
				done, err := c.reconcile(ctx, true)
				must(t, !done && err != nil, "restart released issued runner")
				mustComplete(t, c, req)
			}
		})
	}
}

func TestMainSupervisionAndTargetedRecovery(t *testing.T) {
	t.Run("failed_queue_leaves_sibling_serving_and_retains_reservation", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			failed, broken, store := newFixture(t)
			healthy, world, _ := newFixture(t)
			healthy.state.Config.Repository = "example/healthy"
			broken.generateErr = context.DeadlineExceeded
			bad, good := testPlatform(t, ctx, failed, &controlledMessages{initial: 1}), testPlatform(t, ctx, healthy, &controlledMessages{})
			_, err := newDeviceRouter("", []*coordinatorLoop{bad.loop, good.loop})
			noErr(t, err)
			results, failedRes, allDone := make(chan error, 2), make(chan error, 1), make(chan error, 1)
			go func() { err := bad.run(ctx, false); failedRes <- err; results <- err }()
			go func() { results <- good.run(ctx, false) }()
			go func() { allDone <- waitForCoordinators(results, 2, false) }()
			must(t, errors.Is(<-failedRes, context.DeadlineExceeded), "expected deadline error")
			synctest.Wait()
			select {
			case err := <-allDone:
				t.Fatal("healthy sibling stopped", err)
			default:
			}
			saved := mustLoad(t, store, failed.state.Config)
			must(t, singleLease(saved) != nil && singleLease(saved).RunnerID == 0, "uncertain registration journal lost")
			failed.state, broken.generateErr = saved, nil
			restarted := testPlatform(t, ctx, failed, &controlledMessages{initial: 1})
			restartDone := make(chan error, 1)
			go func() { restartDone <- restarted.run(ctx, false) }()
			synctest.Wait()
			mustInvoke(t, restarted.loop, func(context.Context) error {
				must(t, len(failed.state.Leases) == 0 && broken.dispatched == 0, "restart replayed registration")
				return nil
			})
			restarted.cancel()
			noErr(t, <-restartDone)
			must(t, mustLoopDemand(t, good.loop, 1) == 1 && world.dispatched == 1, "sibling cannot provision")
			mustInvoke(t, good.loop, func(context.Context) error { finishRun(world.run, "success"); return nil })
			must(t, mustLoopDemand(t, good.loop, 0) == 0, "sibling cannot clean up")
			cancel()
			must(t, errors.Is(<-allDone, context.DeadlineExceeded), "expected failure")
		})

		c, _, _, req := localFixture(t)
		mustAccept(t, c, req)
		c.device.wait(c.state.Owner)
		failure := errors.New("journal unavailable")
		c.save = func(*state) error { return failure }
		stream := &controlledMessages{initial: 1, messages: make(chan *scaleset.RunnerScaleSetMessage, 1)}
		stream.messages <- &scaleset.RunnerScaleSetMessage{
			MessageID: 1, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 1},
			JobStartedMessages: []*scaleset.JobStarted{{RunnerName: req.Runner, RunnerID: singleLease(c.state).RunnerID}},
		}
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		must(t, errors.Is(testPlatform(t, ctx, c, stream).run(ctx, false), failure), "expected journal failure")
		must(t, len(c.device.waiting) == 0 && c.device.slots[0].owner == c.state.Owner && singleLease(c.state) != nil, "failed worker broke queue state")
	})

	t.Run("interrupted_recovery_shutdown_filtering_and_targeted_scope", func(t *testing.T) {
		c, w, store := newFixture(t)
		mustDemand(t, c, 1)
		w.run.Status = "completed"
		started := make(chan struct{})
		w.onDeleteSecret = func(ctx context.Context, _ string) error { close(started); <-ctx.Done(); return ctx.Err() }
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		worker := &platformCoordinator{loop: newCoordinatorLoop(ctx, c)}
		results := make(chan error, 1)
		go func() { results <- worker.run(ctx, true) }()
		select {
		case <-started:
		case <-ctx.Done():
			t.Fatal("recovery did not reach cleanup")
		}
		cancel()
		must(t, errors.Is(waitForCoordinators(results, 1, true), context.Canceled), "expected cancel")
		saved := mustLoad(t, store, testConfig)
		must(t, singleLease(saved) != nil && singleLease(saved).CleanupIntent, "cleanup obligation lost")

		failure := errors.New("cleanup failed")
		for _, recoverOnly := range []bool{false, true} {
			ch := make(chan error, 3)
			ch <- context.Canceled
			ch <- context.DeadlineExceeded
			ch <- failure
			err := waitForCoordinators(ch, 3, recoverOnly)
			must(t, errors.Is(err, failure) && errors.Is(err, context.Canceled) == recoverOnly && errors.Is(err, context.DeadlineExceeded), recoverOnly, err)
		}

		first, _, _, req := localFixture(t)
		sibling, world, _ := multipleFallbackFixture(t, 1)
		sibling.device.pollNow(0)
		mustDemand(t, sibling, 1)
		other := requestFor(mustOffer(t, sibling.device, 0))
		name := "yieldd-bootstrap-00000000-0000-0000-0000-000000000001"
		healthy := &assignment{coordinator: sibling}
		noErr(t, healthy.replace(&lease{Name: name, Created: time.Now().UTC()}))
		noErr(t, healthy.provisionHosted(t.Context()))
		sibling.state.Config.Repository = "example/yieldd-bootstrap-sibling"
		ctx2, cancel2 := context.WithCancel(t.Context())
		cancel2()
		must(t, errors.Is(sibling.assigned(other.Runner).recover(ctx2), context.Canceled) && !sibling.assigned(other.Runner).lease.CleanupIntent, "canceled recover mutated state")
		noErr(t, sibling.assigned(other.Runner).recover(t.Context()))
		must(t, sibling.assigned(other.Runner).lease == nil && first.assigned(req.Runner).lease != nil && sibling.assigned(name).lease != nil && world.getCalls == 0, "wrong recovery scope")

		dir := t.TempDir()
		cfg := testConfig
		path := filepath.Join(dir, queueDirectory(cfg))
		s2, err := openStore(path)
		noErr(t, err)
		mustLoad(t, s2, cfg)
		_ = s2.Close()
		data, _ := os.ReadFile(filepath.Join(path, "state.json"))
		cfg.Fallback = `"changed"`
		missing := cfg
		missing.Repository = "example/missing"
		for _, q := range []string{cfg.Repository, missing.Repository, "wrong/queue"} {
			must(t, recoverAssignment(t.Context(), dir, []config{cfg, missing}, q+"/linux/"+fixtureRunner, "unused") != nil, "accepted nonexistent", q)
		}
		after, err := os.ReadFile(filepath.Join(path, "state.json"))
		must(t, err == nil && string(after) == string(data), "recovery changed route")
		_, err = os.Stat(filepath.Join(dir, queueDirectory(missing)))
		must(t, errors.Is(err, os.ErrNotExist), "recovery created queue")
	})
}

func TestErrorClassifications(t *testing.T) {
	for _, tc := range []struct {
		err  error
		kind string
	}{
		{context.Canceled, "request canceled"},
		{context.DeadlineExceeded, "request timed out"},
		{io.EOF, "empty response"},
		{io.ErrUnexpectedEOF, "incomplete response"},
		{&json.SyntaxError{Offset: 7}, "invalid response"},
		{&json.UnmarshalTypeError{Value: "private-jit", Type: reflect.TypeFor[int]()}, "invalid response"},
		{&url.Error{Op: "GET", URL: "https://private-token", Err: io.ErrClosedPipe}, "request did not complete"},
		{&url.Error{Op: "GET", URL: "https://private-token", Err: io.EOF}, "request did not complete"},
		{&url.Error{Op: "GET", URL: "https://private-token", Err: context.DeadlineExceeded}, "request timed out"},
		{errors.New("private-jit secret-token"), "unclassified error"},
	} {
		err := &sdkError{"find scale set", fmt.Errorf("private-jit secret-token: %w", tc.err)}
		mustf(t, err.Error() == "Scale Set API find scale set failed: "+tc.kind+" (response details withheld)" && errors.Is(err, tc.err), "%v", err)
	}
	failure := errors.New("persist cleanup intent: disk full")
	for _, tc := range []struct {
		err  error
		only bool
	}{
		{nil, false}, {context.Canceled, true}, {fmt.Errorf("listener: %w", context.Canceled), true},
		{errors.Join(context.Canceled, &callbackError{context.Canceled}), true}, {context.DeadlineExceeded, false},
		{failure, false}, {errors.Join(context.Canceled, failure), false},
		{fmt.Errorf("listener: %w", &callbackError{errors.Join(context.Canceled, failure)}), false},
		{errors.Join(context.Canceled, context.DeadlineExceeded), false}, {&journalWriteError{context.Canceled}, false},
	} {
		mustf(t, onlyCancellation(tc.err) == tc.only, "onlyCancellation(%v)", tc.err)
	}
	for _, tc := range []struct {
		err   error
		retry bool
	}{
		{nil, false}, {fmt.Errorf("runner: %w", bootstrapIdentityMismatch), true},
		{errors.Join(bootstrapIdentityMismatch, statusReadError(&apiError{502})), true},
		{statusReadError(&apiError{429}), true}, {errors.Join(bootstrapIdentityMismatch, &apiError{502}), false},
		{statusReadError(&url.Error{Err: io.ErrClosedPipe}), true}, {errors.Join(bootstrapIdentityMismatch, &apiError{403}), false},
		{errors.Join(bootstrapIdentityMismatch, context.Canceled), false}, {&journalWriteError{context.DeadlineExceeded}, false},
	} {
		mustf(t, retryableBootstrapVerification(tc.err) == tc.retry, "retryableBootstrapVerification(%v)", tc.err)
	}
}
