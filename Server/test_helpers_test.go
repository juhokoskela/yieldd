package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/actions/scaleset"
	"github.com/actions/scaleset/listener"
	"github.com/golang-jwt/jwt/v4"
	"github.com/google/uuid"
)

const (
	testDevice = "01234567-89ab-4def-8123-456789abcdef"
	testToken  = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
)

var testConfig = config{Repository: "example/application", Infrastructure: "example/infrastructure", Fallback: `"ubuntu-24.04"`}

func noErr(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func must(t *testing.T, cond bool, args ...any) {
	t.Helper()
	if !cond {
		t.Fatal(args...)
	}
}

func mustf(t *testing.T, cond bool, format string, args ...any) {
	t.Helper()
	if !cond {
		t.Fatalf(format, args...)
	}
}

func assertDevErr(t *testing.T, err error, status int) {
	t.Helper()
	var rej *deviceError
	mustf(t, errors.As(err, &rej) && rej.status == status, "got %v, want device status %d", err, status)
}

func busyErr(err error) func(context.Context, string, int) (bool, error) {
	return func(context.Context, string, int) (bool, error) { return false, err }
}

func expireLocal(c *coordinator, runner string, ago time.Duration) {
	c.state.Leases[runner].Local.Expires = time.Now().Add(-ago)
}

func finishRun(r *workflowRun, conclusion string) { r.Status, r.Conclusion = "completed", conclusion }

func recvWake(t *testing.T, ch <-chan struct{}, msg string) {
	t.Helper()
	select {
	case <-ch:
	default:
		t.Fatal(msg)
	}
}

func drainWake(ch <-chan struct{}) {
	select {
	case <-ch:
	default:
	}
}

func assertSpaced(t *testing.T, got []time.Time, want int, minGap time.Duration) {
	t.Helper()
	mustf(t, len(got) == want, "expected %d attempts, got %d (%v)", want, len(got), got)
	for i := 1; i < len(got); i++ {
		mustf(t, got[i].Sub(got[i-1]) >= minGap, "tight retry loop: gap=%v < %v", got[i].Sub(got[i-1]), minGap)
	}
}

type fakeWorld struct {
	getRunMu                                       sync.Mutex
	events                                         []string
	runner                                         *scaleset.RunnerReference
	runners                                        map[string]*scaleset.RunnerReference
	nextID                                         int
	run                                            *workflowRun
	runs                                           map[int64]*workflowRun
	secret                                         string
	dispatched                                     int
	fallback                                       string
	generateErr, dispatchErr, secretErr, deleteErr error
	busy                                           bool
	beforeGenerate, beforeDispatch, afterSecret    func()
	cancelErr                                      error
	beforeCancel                                   func()
	findCalls, getCalls                            int
	getErr                                         error
	assignedJobs                                   int
	demandErr, lookupErr                           error
	demandCalls                                    int

	onGetScaleSet  func(context.Context, int) (*scaleset.RunnerScaleSet, error)
	onGenerate     func(context.Context, *scaleset.RunnerScaleSetJitRunnerSetting, int) (*scaleset.RunnerScaleSetJitRunnerConfig, error)
	onGetRunner    func(context.Context, string) (*scaleset.RunnerReference, error)
	onRemoveRunner func(context.Context, int64) error
	onPutSecret    func(context.Context, string, string) error
	onDeleteSecret func(context.Context, string) error
	onDispatch     func(context.Context, *lease, string) (int64, error)
	onFindRun      func(context.Context, *lease) (*workflowRun, error)
	onGetRun       func(context.Context, int64) (*workflowRun, error)
	onCancelRun    func(context.Context, int64) error
	onRunnerBusy   func(context.Context, string, int) (bool, error)
}

func (f *fakeWorld) GetRunnerScaleSetByID(ctx context.Context, id int) (*scaleset.RunnerScaleSet, error) {
	if f.onGetScaleSet != nil {
		return f.onGetScaleSet(ctx, id)
	}
	f.demandCalls++
	return &scaleset.RunnerScaleSet{ID: id, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: f.assignedJobs}}, f.demandErr
}

func (f *fakeWorld) GenerateJitRunnerConfig(ctx context.Context, s *scaleset.RunnerScaleSetJitRunnerSetting, id int) (*scaleset.RunnerScaleSetJitRunnerConfig, error) {
	if f.onGenerate != nil {
		return f.onGenerate(ctx, s, id)
	}
	f.events = append(f.events, "register")
	if f.beforeGenerate != nil {
		f.beforeGenerate()
	}
	if f.generateErr != nil {
		return nil, f.generateErr
	}
	runnerID := 7
	if f.runners != nil {
		f.nextID++
		runnerID = f.nextID
	}
	f.runner = &scaleset.RunnerReference{ID: runnerID, Name: s.Name, RunnerScaleSetID: id}
	if f.runners != nil {
		f.runners[s.Name] = f.runner
	}
	return &scaleset.RunnerScaleSetJitRunnerConfig{Runner: f.runner, EncodedJITConfig: "private-jit"}, nil
}

func (f *fakeWorld) GetRunnerByName(ctx context.Context, name string) (*scaleset.RunnerReference, error) {
	if f.onGetRunner != nil {
		return f.onGetRunner(ctx, name)
	}
	if f.runners != nil {
		return f.runners[name], f.lookupErr
	}
	return f.runner, f.lookupErr
}

func (f *fakeWorld) RemoveRunner(ctx context.Context, id int64) error {
	if f.onRemoveRunner != nil {
		return f.onRemoveRunner(ctx, id)
	}
	if f.runners != nil {
		for name, runner := range f.runners {
			if int64(runner.ID) == id {
				delete(f.runners, name)
				return nil
			}
		}
		return errors.New("test removed an unknown runner")
	}
	f.events = append(f.events, "remove-runner")
	f.runner = nil
	return nil
}

func (f *fakeWorld) putSecret(ctx context.Context, name, value string) error {
	if f.onPutSecret != nil {
		return f.onPutSecret(ctx, name, value)
	}
	f.events = append(f.events, "secret")
	if f.secretErr != nil {
		return f.secretErr
	}
	f.secret = value
	if f.afterSecret != nil {
		f.afterSecret()
	}
	return nil
}

func (f *fakeWorld) deleteSecret(ctx context.Context, name string) error {
	if f.onDeleteSecret != nil {
		return f.onDeleteSecret(ctx, name)
	}
	return f.defaultDeleteSecret()
}

func (f *fakeWorld) defaultDeleteSecret() error {
	f.events = append(f.events, "remove-secret")
	if f.deleteErr != nil {
		return f.deleteErr
	}
	f.secret = ""
	return nil
}

func (f *fakeWorld) dispatch(ctx context.Context, l *lease, fallback string) (int64, error) {
	if f.onDispatch != nil {
		return f.onDispatch(ctx, l, fallback)
	}
	f.fallback = fallback
	f.events = append(f.events, "dispatch")
	f.dispatched++
	if f.beforeDispatch != nil {
		f.beforeDispatch()
	}
	f.run = &workflowRun{ID: 99, Path: ".github/workflows/runner-bootstrap.yml", DisplayTitle: "Bootstrap " + l.Name, Status: "queued"}
	if f.dispatchErr != nil {
		return 0, f.dispatchErr
	}
	if f.runs != nil {
		f.run.ID += int64(f.dispatched)
		f.runs[f.run.ID] = f.run
	}
	return f.run.ID, nil
}

func (f *fakeWorld) findRun(ctx context.Context, l *lease) (*workflowRun, error) {
	if f.onFindRun != nil {
		return f.onFindRun(ctx, l)
	}
	f.findCalls++
	if f.run == nil || f.run.DisplayTitle != "Bootstrap "+l.Name {
		return nil, nil
	}
	if f.run.ID <= 0 {
		return nil, errors.New("discovered bootstrap has an invalid run ID")
	}
	cp := *f.run
	return &cp, nil
}

func (f *fakeWorld) getRun(ctx context.Context, id int64) (*workflowRun, error) {
	if f.onGetRun != nil {
		return f.onGetRun(ctx, id)
	}
	return f.defaultGetRun(id)
}

func (f *fakeWorld) defaultGetRun(id int64) (*workflowRun, error) {
	f.getRunMu.Lock()
	defer f.getRunMu.Unlock()
	f.getCalls++
	if f.getErr != nil {
		return nil, f.getErr
	}
	var src *workflowRun
	if f.runs != nil {
		if src = f.runs[id]; src == nil {
			return nil, errors.New("test looked up an unknown bootstrap")
		}
	} else if src = f.run; src == nil {
		return nil, nil
	}
	cp := *src
	return &cp, nil
}

func (f *fakeWorld) cancelRun(ctx context.Context, id int64) error {
	if f.onCancelRun != nil {
		return f.onCancelRun(ctx, id)
	}
	f.events = append(f.events, "cancel")
	if f.beforeCancel != nil {
		f.beforeCancel()
	}
	return f.cancelErr
}

func (f *fakeWorld) runnerBusy(ctx context.Context, repo string, id int) (bool, error) {
	if f.onRunnerBusy != nil {
		return f.onRunnerBusy(ctx, repo, id)
	}
	return f.busy, nil
}

func newFixture(t *testing.T) (*coordinator, *fakeWorld, *stateStore) {
	t.Helper()
	store, err := openStore(filepath.Join(t.TempDir(), "state"))
	noErr(t, err)
	t.Cleanup(func() { store.Close() })
	saved := mustLoad(t, store, testConfig)
	saved.ScaleSetID = 3
	noErr(t, store.save(saved))
	world := &fakeWorld{assignedJobs: 1}
	return &coordinator{
		state: saved, save: store.save, runners: world, bootstrap: world,
		device: newDeviceQueue(nil), logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		maxFallbackRunners: defaultMaxFallbackRunners,
	}, world, store
}

func localFixture(t *testing.T) (*coordinator, *fakeWorld, *stateStore, deviceRequest) {
	t.Helper()
	c, w, store := newFixture(t)
	c.state.Config.DeviceID = testDevice
	c.device.pollNow(0)
	must(t, mustDemand(t, c, 1) == 1, "expected 1 offer")
	return c, w, store, deviceRequest{DeviceID: testDevice, Owner: c.state.Owner, Runner: singleLease(c.state).Name}
}

func concurrentFixture(t *testing.T, slots int) (*coordinator, *fakeWorld, *stateStore) {
	t.Helper()
	c, w, store := newFixture(t)
	c.state.Config.DeviceID, w.runners = testDevice, make(map[string]*scaleset.RunnerReference)
	for i := range slots {
		c.device.pollNow(i)
	}
	return c, w, store
}

func multipleFallbackFixture(t *testing.T, limit int) (*coordinator, *fakeWorld, *stateStore) {
	t.Helper()
	c, w, store := concurrentFixture(t, 0)
	w.runs, c.maxFallbackRunners, w.assignedJobs = make(map[int64]*workflowRun), limit, maximumAssignments
	return c, w, store
}

func singleLease(s *state) *lease {
	if len(s.Leases) > 1 {
		panic("test expected at most one assignment")
	}
	for _, l := range s.Leases {
		return l
	}
	return nil
}

func requestFor(offer *deviceOffer) deviceRequest {
	return deviceRequest{DeviceID: testDevice, Owner: offer.Owner, Runner: offer.Runner, Slot: offer.Slot}
}

func issueLocal(t *testing.T, c *coordinator, slot, count int) deviceRequest {
	t.Helper()
	mustDemand(t, c, count)
	offer := mustOffer(t, c.device, slot)
	mustf(t, offer.Slot == slot, "offer slot %d, want %d", offer.Slot, slot)
	req := requestFor(offer)
	mustAccept(t, c, req)
	return req
}

func issueSlots(t *testing.T, c *coordinator, slots, count int) []deviceRequest {
	t.Helper()
	reqs := make([]deviceRequest, slots)
	for slot := range slots {
		reqs[slot] = issueLocal(t, c, slot, count)
	}
	return reqs
}

func demandN(t *testing.T, c *coordinator, times, count int) {
	t.Helper()
	for range times {
		mustDemand(t, c, count)
	}
}

func checkJournalOmitsCredential(t *testing.T, c *coordinator, store *stateStore) {
	t.Helper()
	save := c.save
	c.save = func(s *state) error {
		if err := save(s); err != nil {
			return err
		}
		data, err := store.root.ReadFile("state.json")
		noErr(t, err)
		must(t, !strings.Contains(string(data), "private-jit") && !strings.Contains(string(data), `"jit"`), "credential reached journal")
		return nil
	}
}

func mustDemand(t *testing.T, c *coordinator, count int) int {
	t.Helper()
	n, err := c.HandleDesiredRunnerCount(t.Context(), count)
	noErr(t, err)
	return n
}

func mustLoopDemand(t *testing.T, loop *coordinatorLoop, count int) int {
	t.Helper()
	n, err := loop.HandleDesiredRunnerCount(t.Context(), count)
	noErr(t, err)
	return n
}

func mustAccept(t *testing.T, c *coordinator, req deviceRequest) *deviceCredential {
	t.Helper()
	cred, err := c.acceptDevice(t.Context(), req)
	noErr(t, err)
	return cred
}

func mustRenew(t *testing.T, c *coordinator, req deviceRequest) *deviceAuthorization {
	t.Helper()
	auth, err := c.renewDevice(t.Context(), req)
	noErr(t, err)
	return auth
}

func mustComplete(t *testing.T, c *coordinator, req deviceRequest) {
	t.Helper()
	noErr(t, c.completeDevice(t.Context(), req))
}

func (s *stateStore) load(cfg config) (*state, error) {
	p := platformCoordinator{store: s}
	return p.loadState(cfg, true)
}

func mustLoad(t *testing.T, store *stateStore, cfg config) *state {
	t.Helper()
	saved, err := store.load(cfg)
	noErr(t, err)
	return saved
}

func mustOffer(t *testing.T, q *deviceQueue, slot int) *deviceOffer {
	t.Helper()
	offer := q.pollNow(slot)
	mustf(t, offer != nil, "missing offer on slot %d", slot)
	return offer
}

func mustJobStarted(t *testing.T, c *coordinator, runner string, id int, runID int64) {
	t.Helper()
	noErr(t, c.HandleJobStarted(t.Context(), &scaleset.JobStarted{RunnerName: runner, RunnerID: id, WorkflowRunID: runID}))
}

func mustJobCompleted(t *testing.T, c *coordinator, runner string, id int, runID int64, result string) {
	t.Helper()
	noErr(t, c.HandleJobCompleted(t.Context(), &scaleset.JobCompleted{RunnerName: runner, RunnerID: id, WorkflowRunID: runID, Result: result}))
}

func mustInvoke(t *testing.T, loop *coordinatorLoop, fn func(context.Context) error) {
	t.Helper()
	noErr(t, loop.invoke(t.Context(), fn))
}

func mustRouter(t *testing.T, loops ...*coordinatorLoop) *deviceRouter {
	t.Helper()
	r, err := newDeviceRouter(testDevice, loops)
	noErr(t, err)
	return r
}

func startLoop(t *testing.T, c *coordinator) (*coordinatorLoop, *deviceRouter) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	loop := newCoordinatorLoop(ctx, c)
	router, err := newDeviceRouter(testDevice, []*coordinatorLoop{loop})
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	startLoops(t, cancel, []*coordinatorLoop{loop})
	return loop, router
}

func startOfferLoop(t *testing.T, c *coordinator) (*coordinatorLoop, func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	loop := newCoordinatorLoop(ctx, c)
	done := make(chan error, 1)
	go func() { done <- loop.run() }()
	if _, err := loop.HandleDesiredRunnerCount(t.Context(), 1); err != nil {
		cancel()
		<-done
		t.Fatal(err)
	}
	return loop, func() {
		cancel()
		if err := <-done; err != nil {
			t.Error("coordinator loop:", err)
		}
	}
}

func issuedWithSiblingOffer(t *testing.T, c *coordinator, count int) (deviceRequest, *deviceOffer) {
	t.Helper()
	slot0 := issueLocal(t, c, 0, count)
	mustDemand(t, c, 2)
	return slot0, mustOffer(t, c.device, 1)
}

func waitUntil(t *testing.T, cond func() bool, msg string) {
	t.Helper()
	for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if cond() {
			return
		}
	}
	t.Fatal(msg)
}

func (q *deviceQueue) slotIdle(index int) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.slots[index].idle(time.Now())
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func deviceHandlerFor(t *testing.T, loop *coordinatorLoop, token string) http.Handler {
	t.Helper()
	return mustRouter(t, loop).deviceHandler(token)
}

func routerFixture(t *testing.T, localOnly bool) (*deviceRouter, []*coordinatorLoop, []*fakeWorld) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	var loops []*coordinatorLoop
	var worlds []*fakeWorld
	for _, repo := range []string{"example/a", "example/b"} {
		worker, world, _ := newFixture(t)
		worker.state.Config.Repository, worker.state.Config.DeviceID, worker.state.Config.LocalOnly = repo, testDevice, localOnly
		if localOnly {
			worker.state.Config.Fallback = ""
		}
		loops, worlds = append(loops, newCoordinatorLoop(ctx, worker)), append(worlds, world)
	}
	router, err := newDeviceRouter(testDevice, loops)
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	startLoops(t, cancel, loops)
	return router, loops, worlds
}

func startLoops(t *testing.T, cancel context.CancelFunc, loops []*coordinatorLoop) {
	t.Helper()
	done := make(chan error, len(loops))
	for _, loop := range loops {
		go func() { done <- loop.run() }()
	}
	t.Cleanup(func() {
		cancel()
		for range loops {
			if err := <-done; err != nil && !onlyCancellation(err) {
				t.Error(err)
			}
		}
	})
}

func requestDevice(handler http.Handler, action string, req deviceRequest) *httptest.ResponseRecorder {
	data, _ := json.Marshal(req)
	r := httptest.NewRequest("POST", "/v1/"+action, strings.NewReader(string(data)))
	r.Header.Set("Authorization", "Bearer "+testToken)
	out := httptest.NewRecorder()
	handler.ServeHTTP(out, r)
	return out
}

type controlledMessages struct {
	initial  int
	messages chan *scaleset.RunnerScaleSetMessage
	delete   func(context.Context, int) error
	acquire  func(context.Context, []int64) error
	get      func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error)
	close    func(context.Context) error
}

func (s *controlledMessages) Session() scaleset.RunnerScaleSetSession {
	return scaleset.RunnerScaleSetSession{SessionID: uuid.New(), Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: s.initial}}
}

func (s *controlledMessages) GetMessage(ctx context.Context, _, capacity int) (*scaleset.RunnerScaleSetMessage, error) {
	if s.get != nil {
		return s.get(ctx, capacity)
	}
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case msg := <-s.messages:
		return msg, nil
	}
}

func (s *controlledMessages) Close(ctx context.Context) error {
	if s.close != nil {
		return s.close(ctx)
	}
	return nil
}

func (s *controlledMessages) DeleteMessage(ctx context.Context, id int) error {
	if s.delete != nil {
		return s.delete(ctx, id)
	}
	return nil
}

func (s *controlledMessages) AcquireJobs(ctx context.Context, ids []int64) ([]int64, error) {
	if s.acquire != nil {
		if err := s.acquire(ctx, ids); err != nil {
			return nil, err
		}
	}
	return ids, nil
}

func testPlatform(t *testing.T, ctx context.Context, c *coordinator, stream *controlledMessages) *platformCoordinator {
	t.Helper()
	ctx, cancel := context.WithCancel(ctx)
	loop := newCoordinatorLoop(ctx, c)
	messages, err := listener.New(&shutdownAwareListenerClient{Client: stream, lifetime: ctx, loop: loop}, listener.Config{ScaleSetID: c.state.ScaleSetID, MaxRunners: maximumAssignments})
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	return &platformCoordinator{
		cancel: cancel, loop: loop, messages: messages, session: stream, scaleSetID: c.state.ScaleSetID,
		newSession: func(context.Context) (listenerSession, error) { return stream, nil },
	}
}

func sdkAuthentication(t *testing.T) func(*http.Request, string) (int, string) {
	t.Helper()
	token, err := jwt.NewWithClaims(jwt.SigningMethodHS256, jwt.RegisteredClaims{
		ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Hour)),
	}).SignedString([]byte("test-only"))
	noErr(t, err)
	return func(r *http.Request, tenant string) (int, string) {
		switch {
		case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/registration-token"):
			return http.StatusCreated, `{"token":"test-registration-token"}`
		case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/runner-registration"):
			return http.StatusOK, fmt.Sprintf(`{"url":%q,"token":%q}`, tenant, token)
		default:
			return 0, ""
		}
	}
}
