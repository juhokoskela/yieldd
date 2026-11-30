package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"net/http"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/actions/scaleset"
	"github.com/actions/scaleset/listener"
)

// Each repository/platform queue owns a journal, message session, and serialized lifecycle.
type platformCoordinator struct {
	initialize         func(context.Context, *state) error
	cancel             context.CancelFunc
	store              *stateStore
	loop               *coordinatorLoop
	session            listenerSession
	messages           *listener.Listener
	scaleSetID         int
	newSession         func(context.Context) (listenerSession, error)
	startupJournalErr  error
	pendingInitialSave bool
}

type listenerSession interface {
	listener.Client
	Close(context.Context) error
}

const listenerRetryDelay = 5 * time.Second
const listenerMaximumRetryDelay = time.Minute

func openPlatformCoordinator(ctx context.Context, cfg config, directory, token string, recoverOnly bool, maxFallbackRunners int) (_ *platformCoordinator, err error) {
	defer func() {
		if err != nil {
			err = fmt.Errorf("repository %s platform %s: %w", cfg.Repository, cfg.platform(), err)
		}
	}()
	store, err := openStore(directory)
	if err != nil {
		return nil, err
	}
	p := &platformCoordinator{store: store}
	defer func() {
		if err != nil {
			closeCoordinators(p)
		}
	}()
	saved, err := store.load(cfg)
	if err != nil {
		if recoverOnly || !isJournalWrite(err) {
			return nil, err
		}
		p.startupJournalErr = err
		p.pendingInitialSave = true
	}
	p.initialize = func(ctx context.Context, saved *state) error {
		return p.initializeLoop(ctx, saved, token, recoverOnly, maxFallbackRunners)
	}
	if !recoverOnly && p.startupJournalErr == nil {
		p.startupJournalErr = store.dropOffers(saved)
	}
	if err := p.initialize(ctx, saved); err != nil {
		return nil, err
	}
	return p, nil
}

func (s *stateStore) dropOffers(saved *state) error {
	// An offered lease has never reached registration. A Mac holding an old
	// offer will get a rejection and poll again after reconnection.
	// Always persist and sync so startup and supervisor reload establish a
	// durability barrier before serving or acknowledging work.
	next := *saved
	next.Leases = maps.Clone(saved.Leases)
	for name, l := range next.Leases {
		if l.Local != nil && l.Local.Phase == localOffered && !l.CleanupIntent {
			delete(next.Leases, name)
		}
	}
	if err := s.save(&next); err != nil {
		return &journalWriteError{err}
	}
	*saved = next
	return nil
}

func (p *platformCoordinator) initializeLoop(ctx context.Context, saved *state, token string, recoverOnly bool, maxFallbackRunners int) error {
	worker, err := newQueueWorker(saved, p.store, token, maxFallbackRunners)
	if err != nil {
		return err
	}
	var sessionClient *scaleset.Client
	cfg := saved.Config
	if !recoverOnly {
		// Session setup can overlap device requests; keep its SDK client independent.
		sessionClient, err = newScaleSetClient("https://github.com/"+cfg.Repository, token)
		if err != nil {
			return &sdkError{"initialize session client", err}
		}
		worker.demandUnavailable = true
	}
	loopContext, cancel := context.WithCancel(ctx)
	p.cancel = cancel
	p.loop = newCoordinatorLoop(loopContext, worker)
	if recoverOnly {
		return nil
	}
	savedID, owner := saved.ScaleSetID, saved.Owner
	p.newSession = func(ctx context.Context) (listenerSession, error) {
		if p.scaleSetID == 0 {
			id, err := ensurePlatformScaleSet(ctx, sessionClient, cfg, savedID)
			if err != nil {
				worker.logger.Warn("Scale set verification failed; provisioning suspended", "error", err)
				return nil, err
			}
			if savedID == 0 {
				if err := p.recordScaleSetID(ctx, id); err != nil {
					return nil, err
				}
			}
			p.scaleSetID = id
		}
		return sessionClient.MessageSessionClient(ctx, p.scaleSetID, owner)
	}
	return nil
}

func (p *platformCoordinator) recordScaleSetID(ctx context.Context, id int) error {
	return p.loop.invoke(ctx, func(context.Context) error {
		worker := p.loop.worker
		next := *worker.state
		next.ScaleSetID = id
		if err := worker.save(&next); err != nil {
			return &journalWriteError{err}
		}
		*worker.state = next
		return nil
	})
}

func newQueueWorker(saved *state, store *stateStore, token string, maxFallbackRunners int) (*coordinator, error) {
	cfg := saved.Config
	logger := slog.Default().With("repository", cfg.Repository, "platform", cfg.platform())
	client, err := newScaleSetClient("https://github.com/"+cfg.Repository, token)
	if err != nil {
		return nil, &sdkError{"initialize client", err}
	}
	api := &githubAPI{base: "https://api.github.com", token: token, infrastructure: cfg.Infrastructure, client: &http.Client{
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
	return &coordinator{state: saved, save: store.save, runners: client, bootstrap: api, logger: logger, maxFallbackRunners: maxFallbackRunners}, nil
}

func newScaleSetClient(configURL, token string) (*scaleset.Client, error) {
	// A lost registration POST must never be retried automatically. Let the SDK
	// create separate HTTP clients, rather than sharing its mutable auth policy.
	return scaleset.NewClientWithPersonalAccessToken(scaleset.NewClientWithPersonalAccessTokenConfig{
		GitHubConfigURL: configURL, PersonalAccessToken: token,
		SystemInfo: scaleset.SystemInfo{System: "yieldd", Version: "prototype", Subsystem: "coordinator"},
	}, scaleset.WithRetryMax(0), scaleset.WithTimeout(60*time.Second))
}

func closeCoordinators(workers ...*platformCoordinator) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	var pending sync.WaitGroup
	for _, worker := range workers {
		pending.Go(func() { worker.close(ctx) })
	}
	pending.Wait()
}

func (p *platformCoordinator) close(ctx context.Context) {
	if p.cancel != nil {
		p.cancel()
	}
	p.closeSession(ctx)
	if err := p.store.Close(); err != nil {
		slog.Error("Close state store", "error", err)
	}
}

func isSessionNotFound(err error) bool {
	// Inspect only the SDK's leading request/status metadata, ignoring the appended response body.
	prefix, _, ok := strings.Cut(err.Error(), "):")
	if !ok {
		return false
	}
	reqPart, meta, ok := strings.Cut(prefix, " failed(")
	if !ok || !strings.HasPrefix(reqPart, "request DELETE ") || !strings.Contains(reqPart, "/sessions/") {
		return false
	}
	return strings.HasPrefix(meta, `status="404 `) || strings.HasPrefix(meta, `status="404"`)
}

func (p *platformCoordinator) closeSession(ctx context.Context) error {
	if p.session == nil {
		return nil
	}
	err := p.session.Close(ctx)
	if err == nil || isSessionNotFound(err) {
		p.session = nil
		return nil
	}
	slog.Error("Close scale set session", "error", &sdkError{"close message session", err})
	return err
}

func (p *platformCoordinator) run(ctx context.Context, recoverOnly bool) error {
	if recoverOnly {
		return recoverUntilDone(ctx, func() (bool, error) { return p.loop.worker.reconcile(ctx, true) })
	}
	defer p.cancel()
	worker := p.loop.worker
	// Remove a failed waiter's FIFO entry, never its issued capacity reservation.
	defer worker.device.forget(worker.state.Owner)
	logger := worker.logger.With("local_only", worker.state.Config.LocalOnly, "fallback", worker.state.Config.Fallback)
	done := make(chan error, 1)
	go func() {
		err := p.loop.run()
		if worker.device != nil {
			worker.device.suspend(worker.state.Owner)
		}
		p.cancel()
		done <- err
	}()
	err := p.listen(logger)
	p.cancel()
	loopErr := <-done
	if ctx.Err() == nil {
		// Release this queue’s session even if healthy siblings keep the process running.
		closeCtx, cancel := context.WithTimeout(context.Background(), listenerRetryDelay)
		p.closeSession(closeCtx)
		cancel()
	}
	if loopErr != nil && !onlyCancellation(loopErr) {
		return loopErr
	}
	if err != nil && !onlyCancellation(err) {
		return err
	}
	return nil
}

// Each run joins its loop before the supervisor reads the journal or replaces the route.
func (p *platformCoordinator) supervise(ctx context.Context, router *deviceRouter) error {
	delay := listenerRetryDelay
	for {
		var err error
		started := time.Now()
		if p.startupJournalErr != nil {
			err, p.startupJournalErr = p.startupJournalErr, nil
		} else {
			err = p.run(ctx, false)
		}
		if !isJournalWrite(err) || ctx.Err() != nil {
			return err
		}
		previous := p.loop.worker
		router.suspend(previous.state.Owner)
		if time.Since(started) >= listenerMaximumRetryDelay {
			delay = listenerRetryDelay
		}
		for {
			previous.logger.Warn("Queue suspended until journal reload", "retry_delay", delay, "error", err)
			if err := waitForRetry(ctx, delay); err != nil {
				return err
			}
			delay = min(2*delay, listenerMaximumRetryDelay)
			err = p.reload(ctx, router, previous)
			if err == nil {
				break
			}
		}
		if paused := p.loop.worker.paused; paused != nil && !p.loop.worker.verificationPaused() && !p.loop.worker.hasActiveLocal() && len(p.loop.worker.state.Leases) == 0 {
			router.suspend(p.loop.worker.state.Owner)
			if ctx.Err() == nil {
				closeCtx, cancel := context.WithTimeout(context.Background(), listenerRetryDelay)
				p.closeSession(closeCtx)
				cancel()
			}
			return paused
		}
	}
}

func (p *platformCoordinator) reload(ctx context.Context, router *deviceRouter, previous *coordinator) error {
	prevState := previous.state
	saved, err := p.store.read()
	if err != nil {
		if !p.pendingInitialSave || !errors.Is(err, os.ErrNotExist) {
			return err
		}
		saved = &state{Config: prevState.Config, Owner: prevState.Owner}
	} else if p.pendingInitialSave && !saved.Config.sameRoute(prevState.Config) {
		old := saved.Config
		if saved.Owner != prevState.Owner || old.Repository != prevState.Config.Repository || old.Platform != prevState.Config.Platform || old.DeviceID != prevState.Config.DeviceID || len(saved.Leases) > 0 || old.validate() != nil || prevState.Config.validate() != nil {
			return errors.New("saved journal belongs to a different queue")
		}
		saved.Config = prevState.Config
	} else if saved.Owner != prevState.Owner || !saved.Config.sameRoute(prevState.Config) || (prevState.ScaleSetID != 0 && saved.ScaleSetID != prevState.ScaleSetID) {
		return errors.New("saved journal belongs to a different queue")
	}
	for name, observed := range previous.observedExpired {
		if l := saved.Leases[name]; l != nil && l.Local.awaitingStart() && l.Local.Expires.Equal(observed) {
			nextLocal := *l.Local
			nextLocal.Expires = expiredSentinel
			nextLease := *l
			nextLease.Local = &nextLocal
			saved.Leases[name] = &nextLease
		}
	}
	for name, conclusion := range previous.pendingCleanupIntent {
		if l := saved.Leases[name]; l != nil && l.Local == nil && !l.CleanupIntent {
			nextLease := *l
			nextLease.CleanupIntent = true
			nextLease.Conclusion = conclusion
			saved.Leases[name] = &nextLease
		}
	}
	if err := p.store.dropOffers(saved); err != nil {
		return err
	}
	p.pendingInitialSave = false
	if p.cancel != nil {
		p.cancel()
	}
	p.scaleSetID, p.messages = 0, nil
	if err := p.initialize(ctx, saved); err != nil {
		return err
	}
	p.loop.worker.carryRuntimeLimits(previous)
	if err := router.rebind(p.loop); err != nil {
		p.cancel()
		return err
	}
	return nil
}

func (p *platformCoordinator) openMessages(ctx context.Context) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if p.session != nil {
		closeCtx, cancel := context.WithTimeout(ctx, listenerRetryDelay)
		err := p.closeSession(closeCtx)
		cancel()
		if err != nil {
			return &sdkError{"close message session", err}
		}
	}
	session, err := p.newSession(ctx)
	if err != nil {
		return &sdkError{"open message session", err}
	}
	p.session = session
	p.messages, err = listener.New(&shutdownAwareListenerClient{Client: session, lifetime: p.loop.ctx, loop: p.loop}, listener.Config{ScaleSetID: p.scaleSetID, MaxRunners: maximumAssignments})
	return err
}

func (p *platformCoordinator) listen(logger *slog.Logger) error {
	ctx := p.loop.ctx
	delay := listenerRetryDelay
	for {
		var err error
		if p.messages == nil {
			err = p.openMessages(ctx)
			if err == nil {
				logger.Info("Serving scale set", "scale_set", p.scaleSetID, "capacity", maximumAssignments, "fallback_capacity", p.loop.worker.maxFallbackRunners)
			}
		}
		if err == nil {
			started := time.Now()
			err = p.messages.Run(ctx, p.loop)
			var callback *callbackError
			if errors.As(err, &callback) {
				return callback
			}
			if ctx.Err() == nil {
				if err := p.loop.suspendProvisioning(); err != nil {
					return err
				}
			}
			if time.Since(started) >= listenerMaximumRetryDelay {
				delay = listenerRetryDelay
			}
			p.messages = nil
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if isJournalWrite(err) {
			return err
		}
		logger.Warn("Demand listener unavailable; retaining assignments", "retry_delay", delay, "error", &sdkError{"listen for demand", err})
		if err := waitForRetry(ctx, delay); err != nil {
			return err
		}
		delay = min(delay*2, listenerMaximumRetryDelay)
	}
}

type scaleSetAPI interface {
	GetRunnerScaleSet(context.Context, int, string) (*scaleset.RunnerScaleSet, error)
	GetRunnerScaleSetByID(context.Context, int) (*scaleset.RunnerScaleSet, error)
	CreateRunnerScaleSet(context.Context, *scaleset.RunnerScaleSet) (*scaleset.RunnerScaleSet, error)
	UpdateRunnerScaleSet(context.Context, int, *scaleset.RunnerScaleSet) (*scaleset.RunnerScaleSet, error)
}

func ensurePlatformScaleSet(ctx context.Context, client scaleSetAPI, cfg config, savedID int) (int, error) {
	name := cfg.scaleSetName()
	desired := &scaleset.RunnerScaleSet{Name: name, RunnerGroupID: 1, Labels: []scaleset.Label{{Name: name, Type: "System"}}, RunnerSetting: scaleset.RunnerSetting{DisableUpdate: true}}
	if cfg.platform() == "linux" {
		desired.Labels = append(desired.Labels, scaleset.Label{Name: "yieldd-linux", Type: "System"})
	}
	var set *scaleset.RunnerScaleSet
	var err error
	operation := fmt.Sprintf("find scale set %q", name)
	if savedID != 0 {
		operation = fmt.Sprintf("get saved scale set %d", savedID)
		set, err = client.GetRunnerScaleSetByID(ctx, savedID)
	} else {
		set, err = client.GetRunnerScaleSet(ctx, 1, name)
	}
	if err != nil {
		return 0, &sdkError{operation, err}
	}
	baseLabels := []scaleset.Label{{Name: name}}
	if set == nil {
		if savedID != 0 {
			return 0, errors.New("saved scale set is missing; refusing to replace its identity")
		}
		set, err = client.CreateRunnerScaleSet(ctx, desired)
	} else {
		if set.ID <= 0 || set.Name != name || set.RunnerGroupID != 1 || (savedID != 0 && set.ID != savedID) {
			return 0, errors.New("scale set identity does not match its platform")
		}
		savedID = set.ID
		if !sameLabels(set.Labels, baseLabels) && !sameLabels(set.Labels, desired.Labels) {
			return 0, fmt.Errorf("scale set %q (%d) has unexpected labels %q", name, set.ID, scaleSetLabelNames(set.Labels))
		}
		if !sameLabels(set.Labels, desired.Labels) || !set.RunnerSetting.DisableUpdate {
			set, err = client.UpdateRunnerScaleSet(ctx, set.ID, desired)
		}
	}
	if err != nil {
		return 0, &sdkError{"configure scale set", err}
	}
	if set == nil || set.ID <= 0 || (savedID != 0 && set.ID != savedID) || set.Name != name || set.RunnerGroupID != 1 {
		return 0, fmt.Errorf("invalid identity in GitHub response for scale set %q", name)
	}
	if !sameLabels(set.Labels, desired.Labels) {
		if cfg.platform() != "linux" || !sameLabels(set.Labels, baseLabels) {
			return 0, fmt.Errorf("scale set %q (%d) has labels %q; expected %q", name, set.ID, scaleSetLabelNames(set.Labels), scaleSetLabelNames(desired.Labels))
		}
		slog.Warn("GitHub did not retain the Linux alias; use runs-on: yieldd",
			"repository", cfg.Repository, "scale_set", set.ID, "alias", "yieldd-linux")
	}
	return set.ID, nil
}

func scaleSetLabelNames(labels []scaleset.Label) []string {
	names := make([]string, len(labels))
	for i, label := range labels {
		names[i] = label.Name
	}
	return names
}

func sameLabels(a, b []scaleset.Label) bool {
	if len(a) != len(b) {
		return false
	}
	for _, want := range b {
		if !slices.ContainsFunc(a, func(got scaleset.Label) bool { return got.Name == want.Name }) {
			return false
		}
	}
	return true
}
