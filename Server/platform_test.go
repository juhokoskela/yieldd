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
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
	"github.com/actions/scaleset/listener"
	"github.com/google/uuid"
	"github.com/hashicorp/go-retryablehttp"
)

type fakeScaleSets struct {
	set, override    *scaleset.RunnerScaleSet
	useOverride      bool
	created, updated int
	requestedName    string
}

func (f *fakeScaleSets) GetRunnerScaleSet(_ context.Context, _ int, name string) (*scaleset.RunnerScaleSet, error) {
	f.requestedName = name
	return f.set, nil
}
func (f *fakeScaleSets) GetRunnerScaleSetByID(context.Context, int) (*scaleset.RunnerScaleSet, error) {
	return f.set, nil
}
func (f *fakeScaleSets) CreateRunnerScaleSet(_ context.Context, set *scaleset.RunnerScaleSet) (*scaleset.RunnerScaleSet, error) {
	f.created++
	if f.useOverride {
		return f.override, nil
	}
	set.ID, f.set = 42, set
	return set, nil
}
func (f *fakeScaleSets) UpdateRunnerScaleSet(_ context.Context, id int, set *scaleset.RunnerScaleSet) (*scaleset.RunnerScaleSet, error) {
	f.updated++
	if f.useOverride {
		return f.override, nil
	}
	set.ID, f.set = id, set
	return set, nil
}

func TestPlatformScaleSetManagement(t *testing.T) {
	for _, status := range []int{200, 403, 429, 503} {
		t.Run(fmt.Sprintf("sdk_lookup/%d", status), func(t *testing.T) {
			auth := sdkAuthentication(t)
			var reqs []string
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				reqs = append(reqs, r.Method+" "+r.URL.Path)
				if code, body := auth(r, "http://"+r.Host+"/"); code != 0 {
					w.WriteHeader(code)
					_, _ = io.WriteString(w, body)
					return
				}
				if r.URL.Path != "/_apis/runtime/runnerscalesets/2" {
					t.Error("unexpected", r.URL.Path)
					w.WriteHeader(400)
					return
				}
				w.WriteHeader(status)
				if status != 200 {
					_, _ = io.WriteString(w, `{"message":"private-jit secret-token"}`)
				}
			}))
			defer server.Close()
			client, err := newScaleSetClient(server.URL+"/owner/repo", "private-pat")
			noErr(t, err)
			_, err = ensurePlatformScaleSet(t.Context(), client, config{Repository: "owner/repo", Platform: "macos"}, 2)
			want := []string{"POST /api/v3/repos/owner/repo/actions/runners/registration-token", "POST /api/v3/actions/runner-registration", "GET /_apis/runtime/runnerscalesets/2"}
			must(t, err != nil && slices.Equal(reqs, want) && strings.Contains(err.Error(), "saved scale set 2") && !strings.Contains(err.Error(), "private-") && !strings.Contains(err.Error(), "secret-token") && transientFailure(err) == (status == 200 || status == 429 || status == 503), status, reqs, err)
			must(t, status != 200 || err.Error() == "Scale Set API get saved scale set 2 failed: empty response (response details withheld)", err)
		})
	}

	t.Run("startup_error_and_runtime_limit", func(t *testing.T) {
		cfg := testConfig
		cfg.Platform = "macos"
		_, err := openPlatformCoordinator(t.Context(), cfg, "relative-state", "test-only", false, defaultMaxFallbackRunners)
		must(t, err != nil && err.Error() == "repository "+cfg.Repository+" platform macos: state directory must be absolute", err)
		dir := filepath.Join(t.TempDir(), "queue")
		for _, limit := range []int{3, 1} {
			p, err := openPlatformCoordinator(t.Context(), testConfig, dir, "test-only", true, limit)
			noErr(t, err)
			func() {
				defer closeCoordinators(p)
				c := p.loop.worker
				_, w, _ := multipleFallbackFixture(t, limit)
				c.runners, c.bootstrap, c.state.ScaleSetID = w, w, 3
				_, err := newDeviceRouter("", []*coordinatorLoop{p.loop})
				noErr(t, err)
				if limit == 3 {
					demandN(t, c, 4, 4)
					must(t, len(c.state.Leases) == 3 && w.dispatched == 3, len(c.state.Leases), w.dispatched)
				} else {
					must(t, len(c.state.Leases) == 3 && c.maxFallbackRunners == 1, len(c.state.Leases), c.maxFallbackRunners)
				}
			}()
		}
	})

	for _, field := range []string{"nil", "id", "name", "group"} {
		t.Run("reject_changed_identity/"+field, func(t *testing.T) {
			orig := &scaleset.RunnerScaleSet{ID: 1, Name: "yieldd", RunnerGroupID: 1, Labels: []scaleset.Label{{Name: "yieldd", Type: "system"}}}
			resp := *orig
			resp.Labels = []scaleset.Label{{Name: "yieldd"}, {Name: "yieldd-linux"}}
			api := &fakeScaleSets{set: orig, override: &resp, useOverride: true}
			switch field {
			case "nil":
				api.override = nil
			case "id":
				resp.ID++
			case "name":
				resp.Name = "yieldd-macos"
			case "group":
				resp.RunnerGroupID++
			}
			_, err := ensurePlatformScaleSet(t.Context(), api, testConfig, 1)
			must(t, err != nil && strings.Contains(err.Error(), "identity") && api.created == 0 && api.updated == 1, err, api)
		})
	}

	t.Run("labels_aliases_and_platform_routing", func(t *testing.T) {
		orig := &scaleset.RunnerScaleSet{ID: 1, Name: "yieldd", RunnerGroupID: 1, Labels: []scaleset.Label{{Name: "yieldd", Type: "system"}}}
		bad := *orig
		bad.Labels = []scaleset.Label{{Name: "yieldd-macos", Type: "system"}}
		_, err := ensurePlatformScaleSet(t.Context(), &fakeScaleSets{set: orig, override: &bad, useOverride: true}, testConfig, 1)
		must(t, err != nil && strings.Contains(err.Error(), "labels") && strings.Contains(err.Error(), "1"), err)

		var logs bytes.Buffer
		prev := slog.Default()
		slog.SetDefault(slog.New(slog.NewTextHandler(&logs, nil)))
		t.Cleanup(func() { slog.SetDefault(prev) })
		api := &fakeScaleSets{set: orig, override: orig, useOverride: true}
		id, err := ensurePlatformScaleSet(t.Context(), api, testConfig, 1)
		must(t, err == nil && id == 1 && api.created == 0 && api.updated == 1, id, err)
		for _, field := range []string{"level=WARN", "scale_set=1", "alias=yieldd-linux", "runs-on: yieldd"} {
			must(t, strings.Contains(logs.String(), field), "missing warning", field)
		}

		for _, savedID := range []int{0, 1} {
			o := &scaleset.RunnerScaleSet{ID: 1, Name: "yieldd", RunnerGroupID: 1, Labels: []scaleset.Label{{Name: "yieldd"}, {Name: "unexpected"}}}
			r := *o
			r.Labels = []scaleset.Label{{Name: "yieldd"}}
			_, err := ensurePlatformScaleSet(t.Context(), &fakeScaleSets{set: o, override: &r, useOverride: true}, testConfig, savedID)
			must(t, err != nil, "accepted unexpected labels")
		}
		for _, platform := range []string{"", "macos"} {
			cfg := testConfig
			cfg.Platform = platform
			a := &fakeScaleSets{override: &scaleset.RunnerScaleSet{ID: 42, Name: cfg.scaleSetName(), RunnerGroupID: 1}, useOverride: true}
			_, err := ensurePlatformScaleSet(t.Context(), a, cfg, 0)
			must(t, err != nil && strings.Contains(err.Error(), "labels") && a.created == 1 && a.updated == 0, platform, err)
		}
		for _, exists := range []bool{false, true} {
			resp := &scaleset.RunnerScaleSet{ID: 42, Name: "yieldd", RunnerGroupID: 1, Labels: []scaleset.Label{{Name: "yieldd"}}}
			a := &fakeScaleSets{override: resp, useOverride: true}
			if exists {
				a.set = resp
			}
			id, err := ensurePlatformScaleSet(t.Context(), a, testConfig, 0)
			must(t, err == nil && id == 42 && (a.created == 1) != exists && (a.updated == 1) == exists, exists, id, err)
		}

		linux := &fakeScaleSets{set: &scaleset.RunnerScaleSet{ID: 7, Name: "yieldd", RunnerGroupID: 1, Labels: []scaleset.Label{{Name: "yieldd"}}}}
		id, err = ensurePlatformScaleSet(t.Context(), linux, testConfig, 7)
		must(t, err == nil && id == 7 && linux.created == 0 && linux.updated == 1 && sameLabels(linux.set.Labels, []scaleset.Label{{Name: "yieldd"}, {Name: "yieldd-linux"}}), id, err)
		_, err = ensurePlatformScaleSet(t.Context(), linux, testConfig, 7)
		must(t, err == nil && linux.updated == 1, err)

		cfg := testConfig
		cfg.Platform = "macos"
		mac := &fakeScaleSets{}
		id, err = ensurePlatformScaleSet(t.Context(), mac, cfg, 0)
		must(t, err == nil && id == 42, id, err)
		mac.set.RunnerSetting.DisableUpdate = false
		_, err = ensurePlatformScaleSet(t.Context(), mac, cfg, 42)
		must(t, err == nil && mac.updated == 1 && mac.set.RunnerSetting.DisableUpdate, err)
		_, err = ensurePlatformScaleSet(t.Context(), mac, cfg, 42)
		must(t, err == nil && mac.updated == 1 && mac.requestedName == "yieldd-macos" && len(mac.set.Labels) == 1 && mac.set.Labels[0].Name == "yieldd-macos", err)
		_, err = ensurePlatformScaleSet(t.Context(), linux, cfg, 7)
		must(t, err != nil, "Linux set reused for macOS")
		_, err = ensurePlatformScaleSet(t.Context(), &fakeScaleSets{}, cfg, 7)
		must(t, err != nil, "missing identity replaced")
		for _, label := range []string{"yieldd", "yieldd-linux", "yieldd-macos", "YIELDD-MACOS"} {
			c := testConfig
			c.Fallback = fmt.Sprintf(`["self-hosted",%q]`, label)
			must(t, c.validate() != nil, "recursive fallback", label)
		}
	})

	t.Run("independent_device_routing_and_state_compat", func(t *testing.T) {
		linux, linuxWorld, linuxStore, linuxReq := localFixture(t)
		mac, macWorld, macStore, macReq := localFixture(t)
		mac.state.Config.Platform, mac.state.Config.Fallback = "macos", `"macos-26"`
		noErr(t, mac.save(mac.state))
		ctx, cancel := context.WithCancel(t.Context())
		linuxLoop, macLoop := newCoordinatorLoop(ctx, linux), newCoordinatorLoop(ctx, mac)
		startLoops(t, cancel, []*coordinatorLoop{linuxLoop, macLoop})
		mux := http.NewServeMux()
		mux.Handle("/v1/macos/", platformDeviceHandler(deviceHandlerFor(t, macLoop, testToken)))
		mux.Handle("/", deviceHandlerFor(t, linuxLoop, testToken))
		call := func(path string, req deviceRequest) *httptest.ResponseRecorder {
			data, _ := json.Marshal(req)
			r := httptest.NewRequest("POST", path, strings.NewReader(string(data))).WithContext(ctx)
			r.Header.Set("Authorization", "Bearer "+testToken)
			resp := httptest.NewRecorder()
			mux.ServeHTTP(resp, r)
			return resp
		}
		for _, tc := range []struct {
			path, platform string
			req            deviceRequest
		}{{"/v1/poll", "linux", linuxReq}, {"/v1/macos/poll", "macos", macReq}} {
			resp := call(tc.path, tc.req)
			var offer deviceOffer
			must(t, json.Unmarshal(resp.Body.Bytes(), &offer) == nil && resp.Code == 200 && offer.Platform == tc.platform, resp, offer)
		}
		must(t, call("/v1/accept", macReq).Code == 409 && call("/v1/macos/accept", macReq).Code == 200 && call("/v1/accept", linuxReq).Code == 200 && call("/v1/macos/complete", linuxReq).Code == 409 && call("/v1/macos/complete", macReq).Code == 200, "routing mismatch")
		must(t, singleLease(mustLoad(t, macStore, mac.state.Config)) == nil && singleLease(mustLoad(t, linuxStore, linux.state.Config)).Local.Phase == localIssued && linuxWorld.dispatched == 0 && macWorld.dispatched == 0, "cross-platform state broken")

		mac2, w2, _, _ := localFixture(t)
		mac2.state.Config.Platform, mac2.state.Config.Fallback = "macos", `["self-hosted","my-mac"]`
		singleLease(mac2.state).Local.Expires = time.Now().Add(-time.Second)
		mustDemand(t, mac2, 1)
		must(t, w2.fallback == mac2.state.Config.Fallback && w2.dispatched == 1, w2.fallback, w2.dispatched)

		c3, _, store3 := newFixture(t)
		_ = store3.save(c3.state)
		saved := mustLoad(t, store3, testConfig)
		must(t, saved.Config.platform() == "linux" && saved.ScaleSetID == c3.state.ScaleSetID, saved)
		changed := testConfig
		changed.Platform = "macos"
		_, err := store3.load(changed)
		must(t, err != nil, "Linux state loaded as macOS")
	})
}

func TestListenerRecoveryAndLifecycle(t *testing.T) {
	for _, demand := range []int{0, 1} {
		t.Run(fmt.Sprintf("outage_suspends_provisioning/demand=%d", demand), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, w, _, req := localFixture(t)
				ctx, cancel := context.WithCancel(t.Context())
				p := testPlatform(t, ctx, c, &controlledMessages{initial: 1, get: func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) {
					return nil, errors.New("listener unavailable")
				}})
				mustRouter(t, p.loop)
				var opened atomic.Int64
				p.newSession = func(context.Context) (listenerSession, error) {
					if opened.Add(1) == 1 {
						return nil, context.DeadlineExceeded
					}
					return &controlledMessages{initial: demand}, nil
				}
				done := make(chan error, 1)
				go func() { done <- p.run(ctx, false) }()
				defer func() { cancel(); <-done }()
				synctest.Wait()
				time.Sleep(listenerRetryDelay)
				synctest.Wait()
				mustInvoke(t, p.loop, func(context.Context) error {
					must(t, len(c.state.Leases) == 0 && w.dispatched == 0 && w.runner == nil, "provisioned while disconnected")
					c.device.pollNow(0)
					return nil
				})
				synctest.Wait()
				mustInvoke(t, p.loop, func(context.Context) error {
					must(t, len(c.state.Leases) == 0 && w.dispatched == 0, "redrove disconnected demand")
					return nil
				})
				time.Sleep(listenerRetryDelay * 2)
				synctest.Wait()
				mustInvoke(t, p.loop, func(context.Context) error {
					must(t, opened.Load() == 2 && len(c.state.Leases) == demand && w.dispatched == 0 && (demand == 0 || singleLease(c.state).Name != req.Runner), "reconnect did not use fresh demand")
					return nil
				})
			})
		})
	}

	t.Run("outage_rejects_unissued_and_reconnect_preserves_issued", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			ctx, cancel := context.WithCancel(t.Context())
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1, get: func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) {
				return nil, errors.New("unavailable")
			}})
			done := make(chan error, 1)
			go func() { done <- p.run(ctx, false) }()
			defer func() { cancel(); <-done }()
			synctest.Wait()
			mustInvoke(t, p.loop, func(ctx context.Context) error {
				cred, err := c.acceptDevice(ctx, req)
				assertDevErr(t, err, http.StatusGone)
				must(t, cred == nil && w.runner == nil, "outage allowed issuance")
				return nil
			})
		})
		synctest.Test(t, func(t *testing.T) {
			c, w, _, req := localFixture(t)
			mustAccept(t, c, req)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			var closed, opened atomic.Int64
			broken := &controlledMessages{
				initial: 1,
				get: func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) {
					return nil, errors.New("private SDK")
				},
				close: func(context.Context) error { closed.Add(1); return nil },
			}
			p := testPlatform(t, ctx, c, broken)
			p.newSession = func(context.Context) (listenerSession, error) {
				if opened.Add(1) == 1 {
					return nil, context.DeadlineExceeded
				}
				return &controlledMessages{}, nil
			}
			done := make(chan error, 1)
			go func() { done <- p.run(ctx, false) }()
			synctest.Wait()
			must(t, opened.Load() == 0 && singleLease(c.state) != nil && c.device.slots[req.Slot].owner != "", "discarded issued capacity or skipped backoff")
			mustInvoke(t, p.loop, func(ctx context.Context) error {
				auth, err := c.renewDevice(ctx, req)
				must(t, err == nil && auth.Continue, "renew failed", err)
				return c.completeDevice(ctx, req)
			})
			time.Sleep(listenerRetryDelay)
			synctest.Wait()
			must(t, opened.Load() == 1 && closed.Load() == 1, opened.Load(), closed.Load())
			time.Sleep(listenerRetryDelay * 2)
			synctest.Wait()
			must(t, opened.Load() == 2 && closed.Load() == 1 && singleLease(c.state) == nil && w.dispatched == 0, "reconnect replayed work")
			cancel()
			noErr(t, <-done)
		})
	})

	t.Run("reconnect_backoff_caps_resets_and_stops_on_shutdown", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, _, _ := newFixture(t)
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			failure := errors.New("listener unavailable")
			broken := &controlledMessages{get: func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) { return nil, failure }}
			p := testPlatform(t, ctx, c, broken)
			opened, attempt := make(chan time.Time, 8), 0
			p.newSession = func(context.Context) (listenerSession, error) {
				attempt++
				opened <- time.Now()
				if attempt == 6 {
					return &controlledMessages{get: func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) {
						time.Sleep(time.Minute + time.Second)
						return nil, failure
					}}, nil
				}
				return broken, nil
			}
			done := make(chan error, 1)
			go func() { done <- p.run(ctx, false) }()
			synctest.Wait()
			last := time.Now()
			for _, delay := range []time.Duration{5 * time.Second, 10 * time.Second, 20 * time.Second, 40 * time.Second, time.Minute, time.Minute} {
				time.Sleep(delay)
				synctest.Wait()
				select {
				case now := <-opened:
					must(t, now.Sub(last) == delay, now.Sub(last), delay)
					last = now
				default:
					t.Fatal("missed deadline", delay)
				}
			}
			time.Sleep(time.Minute + time.Second + listenerRetryDelay)
			synctest.Wait()
			select {
			case now := <-opened:
				must(t, now.Sub(last) == time.Minute+time.Second+listenerRetryDelay, "did not reset backoff", now.Sub(last))
			default:
				t.Fatal("retained max backoff")
			}
			cancel()
			noErr(t, <-done)
		})
		synctest.Test(t, func(t *testing.T) {
			c, _, _ := newFixture(t)
			ctx, cancel := context.WithCancel(t.Context())
			p := testPlatform(t, ctx, c, &controlledMessages{get: func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) {
				return nil, context.DeadlineExceeded
			}})
			p.newSession = func(context.Context) (listenerSession, error) {
				t.Error("reconnected after shutdown")
				return &controlledMessages{}, nil
			}
			done := make(chan error, 1)
			go func() { done <- p.run(ctx, false) }()
			synctest.Wait()
			start := time.Now()
			cancel()
			must(t, <-done == nil && time.Since(start) == 0, "shutdown delayed")
		})
	})

	t.Run("failed_queue_releases_session_and_callback_wins_over_shutdown", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			c, _, _, req := localFixture(t)
			closed := make(chan struct{})
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			p := testPlatform(t, ctx, c, &controlledMessages{initial: 1, close: func(context.Context) error { close(closed); return nil }})
			done := make(chan error, 1)
			go func() { done <- p.run(ctx, false) }()
			synctest.Wait()
			failure := errors.New("journal unavailable")
			err := p.loop.invoke(ctx, func(ctx context.Context) error {
				c.save = func(*state) error { return failure }
				_, err := c.acceptDevice(ctx, req)
				return err
			})
			must(t, errors.Is(err, failure) && errors.Is(<-done, failure), err)
			recvWake(t, closed, "failed queue retained session")
		})
		c, _, _, req := localFixture(t)
		mustAccept(t, c, req)
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		failure := errors.New("journal write failed during shutdown")
		c.save = func(*state) error { cancel(); return failure }
		stream := &controlledMessages{initial: 1, messages: make(chan *scaleset.RunnerScaleSetMessage, 1)}
		stream.messages <- &scaleset.RunnerScaleSetMessage{
			MessageID: 1, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 1},
			JobStartedMessages: []*scaleset.JobStarted{{RunnerName: req.Runner, RunnerID: singleLease(c.state).RunnerID}},
		}
		must(t, errors.Is(testPlatform(t, ctx, c, stream).run(ctx, false), failure), "callback error lost")
	})

	for _, op := range []string{"delete", "acquire"} {
		t.Run("detached_ops_honor_shutdown/"+op, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				c, _, _ := newFixture(t)
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				entered := false
				block := func(ctx context.Context) error {
					entered = true
					select {
					case <-ctx.Done():
						return ctx.Err()
					case <-time.After(59 * time.Second):
						return nil
					}
				}
				stream := &controlledMessages{messages: make(chan *scaleset.RunnerScaleSetMessage, 1)}
				if op == "delete" {
					stream.delete = func(ctx context.Context, _ int) error { return block(ctx) }
				} else {
					stream.acquire = func(ctx context.Context, _ []int64) error { return block(ctx) }
				}
				stream.messages <- &scaleset.RunnerScaleSetMessage{MessageID: 1, Statistics: &scaleset.RunnerScaleSetStatistic{}, JobAvailableMessages: []*scaleset.JobAvailable{{JobMessageBase: scaleset.JobMessageBase{RunnerRequestID: 42}}}}
				p := testPlatform(t, ctx, c, stream)
				done := make(chan error, 1)
				go func() { done <- p.run(ctx, false) }()
				synctest.Wait()
				must(t, entered, "did not reach op")
				start := time.Now()
				cancel()
				must(t, <-done == nil && time.Since(start) == 0, "shutdown blocked on detached op")
			})
		})
	}

	t.Run("shutdown_client_cold_start_and_opening_queue", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		client := shutdownAwareListenerClient{lifetime: ctx}
		must(t, errors.Is(client.DeleteMessage(context.WithoutCancel(ctx), 1), context.Canceled), "expected cancel")
		_, err := client.AcquireJobs(context.WithoutCancel(ctx), []int64{42})
		must(t, errors.Is(err, context.Canceled), err)

		synctest.Test(t, func(t *testing.T) {
			c, w, _ := multipleFallbackFixture(t, 1)
			c.device.pollNow(0)
			req := issueLocal(t, c, 0, 1)
			mustDemand(t, c, 2)
			for name, l := range c.state.Leases {
				if l.Local == nil {
					_ = c.assigned(name).beginCleanup("success")
				}
			}
			c.demandUnavailable = true
			ctx, cancel := context.WithCancel(t.Context())
			loop := newCoordinatorLoop(ctx, c)
			startLoops(t, cancel, []*coordinatorLoop{loop})
			time.Sleep(2 * cleanupRetryDelay)
			synctest.Wait()
			mustInvoke(t, loop, func(ctx context.Context) error {
				must(t, c.fallbackCount() == 1 && c.paused == nil, "hosted cleanup ran before demand")
				auth, err := c.renewDevice(ctx, req)
				must(t, err == nil && auth.Continue, "guest lost auth", err)
				return nil
			})
			must(t, mustLoopDemand(t, loop, 1) == 1 && w.dispatched == 1, w.dispatched)
		})

		c, world, store, req := localFixture(t)
		mustAccept(t, c, req)
		dir := store.root.Name()
		_ = store.Close()
		ctx2, cancel2 := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel2()
		p, err := openPlatformCoordinator(ctx2, c.state.Config, dir, "test-token", false, 1)
		noErr(t, err)
		defer closeCoordinators(p)
		c = p.loop.worker
		c.runners, c.bootstrap = world, world
		mustRouter(t, p.loop)
		must(t, c.demandUnavailable, "restored offers eligible before demand")
		entered := make(chan struct{})
		p.newSession = func(ctx context.Context) (listenerSession, error) {
			close(entered)
			<-ctx.Done()
			return nil, ctx.Err()
		}
		done := make(chan error, 1)
		go func() { done <- p.run(ctx2, false) }()
		<-entered
		mustInvoke(t, p.loop, func(ctx context.Context) error {
			auth, err := c.renewDevice(ctx, req)
			must(t, err == nil && auth.Continue, "guest lost auth", err)
			return c.completeDevice(ctx, req)
		})
		cancel2()
		noErr(t, <-done)

		c2, _, store2, req2 := localFixture(t)
		path := store2.root.Name()
		_ = store2.Close()
		p2, err := openPlatformCoordinator(t.Context(), c2.state.Config, path, "unused", false, 1)
		noErr(t, err)
		defer closeCoordinators(p2)
		saved, err := p2.store.read()
		must(t, err == nil && saved.Leases[req2.Runner] == nil, "old offer held slot", err)

		c3, _, store3 := newFixture(t)
		c3.state.ScaleSetID = 0
		_ = store3.save(c3.state)
		ctx3, cancel3 := context.WithTimeout(t.Context(), 3*time.Second)
		defer cancel3()
		p3 := &platformCoordinator{loop: newCoordinatorLoop(ctx3, c3)}
		failure := errors.New("sync failed")
		c3.save = func(s *state) error { _ = store3.save(s); return failure }
		stopped := make(chan error, 1)
		go func() { stopped <- p3.loop.run() }()
		err = p3.recordScaleSetID(ctx3, 42)
		must(t, isJournalWrite(err) && errors.Is(err, failure) && errors.Is(<-stopped, failure), err)
		saved = mustLoad(t, store3, c3.state.Config)
		must(t, saved.ScaleSetID == 42 && c3.state.ScaleSetID == 0, saved)
	})

	t.Run("upstream_listener_drives_demand", func(t *testing.T) {
		c, world, _ := newFixture(t)
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		loop := newCoordinatorLoop(ctx, c)
		startLoops(t, cancel, []*coordinatorLoop{loop})
		var calls int
		var acquired []int64
		var deleted []int
		stream := &controlledMessages{
			acquire: func(_ context.Context, ids []int64) error { acquired = append(acquired, ids...); return nil },
			delete:  func(_ context.Context, id int) error { deleted = append(deleted, id); return nil },
			get: func(ctx context.Context, capacity int) (*scaleset.RunnerScaleSetMessage, error) {
				if capacity != maximumAssignments {
					t.Error("unexpected capacity", capacity)
				}
				calls++
				switch calls {
				case 1:
					must(t, world.dispatched == 0, "provisioned without demand")
					return &scaleset.RunnerScaleSetMessage{MessageID: 1, Statistics: &scaleset.RunnerScaleSetStatistic{}, JobAvailableMessages: []*scaleset.JobAvailable{{JobMessageBase: scaleset.JobMessageBase{RunnerRequestID: 42}}}}, nil
				case 2:
					must(t, world.dispatched == 0, "job notification provisioned")
					return &scaleset.RunnerScaleSetMessage{MessageID: 2, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 1}}, nil
				case 3:
					must(t, world.dispatched == 1, "assigned count did not provision")
					return nil, nil
				case 4:
					finishRun(world.run, "success")
					return &scaleset.RunnerScaleSetMessage{MessageID: 3, Statistics: &scaleset.RunnerScaleSetStatistic{}}, nil
				default:
					cancel()
					return nil, ctx.Err()
				}
			},
		}
		l, err := listener.New(stream, listener.Config{ScaleSetID: 3, MaxRunners: maximumAssignments})
		noErr(t, err)
		must(t, errors.Is(l.Run(ctx, loop), context.Canceled), "expected cancel")
		must(t, reflect.DeepEqual(acquired, []int64{42}) && reflect.DeepEqual(deleted, []int{1, 2, 3}) && world.dispatched == 1 && world.runner == nil && world.secret == "" && singleLease(c.state) == nil, "listener lifecycle incomplete")
	})
}

func TestSDKReconnectAndParallelSessionShutdown(t *testing.T) {
	t.Run("reopens_session_without_losing_issued_lease", func(t *testing.T) {
		c, _, _, req := localFixture(t)
		mustAccept(t, c, req)
		owner, scaleSetID := c.state.Owner, c.state.ScaleSetID
		auth := sdkAuthentication(t)
		var created, closed atomic.Int64
		polled := make(chan struct{}, 1)
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if code, body := auth(r, "http://"+r.Host+"/"); code != 0 {
				w.WriteHeader(code)
				_, _ = io.WriteString(w, body)
				return
			}
			switch {
			case r.Method == "POST" && r.URL.Path == fmt.Sprintf("/_apis/runtime/runnerscalesets/%d/sessions", scaleSetID):
				var session scaleset.RunnerScaleSetSession
				if err := json.NewDecoder(r.Body).Decode(&session); err != nil || session.OwnerName != owner {
					t.Error("owner changed", session.OwnerName, err)
				}
				attempt := created.Add(1)
				demand := 1
				if attempt > 1 {
					demand = 0
				}
				_ = json.NewEncoder(w).Encode(scaleset.RunnerScaleSetSession{
					SessionID: uuid.New(), OwnerName: owner,
					MessageQueueURL:         fmt.Sprintf("http://%s/messages/%d", r.Host, attempt),
					MessageQueueAccessToken: "test-session-token", Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: demand},
				})
			case r.Method == "DELETE" && strings.HasPrefix(r.URL.Path, fmt.Sprintf("/_apis/runtime/runnerscalesets/%d/sessions/", scaleSetID)):
				closed.Add(1)
				w.WriteHeader(http.StatusNoContent)
			case r.URL.Path == "/messages/1":
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = io.WriteString(w, `{"message":"private-sdk-body"}`)
			case r.URL.Path == "/messages/2":
				select {
				case polled <- struct{}{}:
				default:
				}
				<-r.Context().Done()
			default:
				w.WriteHeader(http.StatusBadRequest)
			}
		}))
		defer server.Close()
		client, err := newScaleSetClient(server.URL+"/owner/repo", "test-pat")
		noErr(t, err)
		ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
		defer cancel()
		var logs bytes.Buffer
		c.logger = slog.New(slog.NewTextHandler(&logs, nil))
		p := &platformCoordinator{
			cancel: cancel, loop: newCoordinatorLoop(ctx, c), scaleSetID: scaleSetID,
			newSession: func(ctx context.Context) (listenerSession, error) {
				return client.MessageSessionClient(ctx, scaleSetID, owner)
			},
		}
		noErr(t, p.openMessages(ctx))
		done := make(chan error, 1)
		go func() { done <- p.run(ctx, false) }()
		select {
		case <-polled:
		case <-ctx.Done():
			cancel()
			<-done
			t.Fatal("did not reach reconnected poll")
		}
		mustInvoke(t, p.loop, func(ctx context.Context) error {
			must(t, singleLease(c.state) != nil && c.device.slots[req.Slot].owner == owner, "discarded issued capacity")
			return c.completeDevice(ctx, req)
		})
		cancel()
		noErr(t, <-done)
		must(t, created.Load() == 2 && closed.Load() == 1 && !strings.Contains(logs.String(), "private-sdk-body") && strings.Contains(logs.String(), "Serving scale set"), created.Load(), closed.Load())
	})

	for _, delay := range []time.Duration{14 * time.Second, time.Minute} {
		t.Run("close_budget/"+delay.String(), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				const queues = 32
				var attempted, completed atomic.Int32
				var workers []*platformCoordinator
				auth := sdkAuthentication(t)
				for range queues {
					store, err := openStore(filepath.Join(t.TempDir(), "state"))
					noErr(t, err)
					transport := &http.Transport{}
					transport.RegisterProtocol("https", roundTripFunc(func(r *http.Request) (*http.Response, error) {
						resp := func(code int, body string) (*http.Response, error) {
							return &http.Response{StatusCode: code, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
						}
						if code, payload := auth(r, "https://test.invalid/tenant/"); code != 0 {
							return resp(code, payload)
						}
						switch {
						case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/sessions"):
							return resp(http.StatusOK, `{"sessionId":"01234567-89ab-4def-8123-456789abcdef"}`)
						case r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/sessions/"):
							attempted.Add(1)
							select {
							case <-time.After(delay):
								completed.Add(1)
								return resp(http.StatusNoContent, "")
							case <-r.Context().Done():
								return nil, r.Context().Err()
							}
						default:
							return nil, fmt.Errorf("unexpected: %s %s", r.Method, r.URL)
						}
					}))
					retry := retryablehttp.NewClient()
					retry.RetryMax, retry.HTTPClient.Transport = 0, transport
					client, err := scaleset.NewClientWithPersonalAccessToken(scaleset.NewClientWithPersonalAccessTokenConfig{
						GitHubConfigURL: "https://github.com/example/application", PersonalAccessToken: "test-only",
					}, scaleset.WithRetryableHTTPClint(retry))
					noErr(t, err)
					session, err := client.MessageSessionClient(t.Context(), 1, "test-owner")
					noErr(t, err)
					workers = append(workers, &platformCoordinator{store: store, session: session})
				}
				started := time.Now()
				closeCoordinators(workers...)
				must(t, time.Since(started) == min(delay, 15*time.Second), time.Since(started))
				must(t, attempted.Load() == queues && (delay >= 15*time.Second || completed.Load() == queues), attempted.Load(), completed.Load())
			})
		})
	}
}
