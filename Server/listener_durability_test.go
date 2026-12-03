package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/actions/scaleset"
	"github.com/google/uuid"
)

func TestListenerJournalFailurePreventsCompletionDelete(t *testing.T) {
	c, world, _, req := localFixture(t)
	mustAccept(t, c, req)
	c.save = func(*state) error { return errors.New("disk full") }
	deleted := false
	stream := &controlledMessages{
		initial:  1,
		messages: make(chan *scaleset.RunnerScaleSetMessage, 1),
		delete:   func(context.Context, int) error { deleted = true; return nil },
	}
	stream.messages <- &scaleset.RunnerScaleSetMessage{
		MessageID: 42, Statistics: &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: 1},
		JobCompletedMessages: []*scaleset.JobCompleted{{RunnerName: req.Runner, RunnerID: world.runner.ID, Result: "success"}},
	}
	p := testPlatform(t, t.Context(), c, stream)
	err := p.run(t.Context(), false)
	must(t, isJournalWrite(err) && !deleted, "completion acknowledged without durable result", err, deleted)
}

func TestRedeliveredStartDoesNotExtendAuthorization(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		c, world, store, req := localFixture(t)
		mustAccept(t, c, req)
		loop, stop := startOfferLoop(t, c)
		defer stop()
		job := &scaleset.JobStarted{RunnerName: req.Runner, RunnerID: world.runner.ID}
		message := &scaleset.RunnerScaleSetMessage{MessageID: 42, JobStartedMessages: []*scaleset.JobStarted{job}}
		lost := errors.New("lost response")
		stream := &controlledMessages{
			get:    func(context.Context, int) (*scaleset.RunnerScaleSetMessage, error) { return message, nil },
			delete: func(context.Context, int) error { return lost },
		}
		client := &shutdownAwareListenerClient{Client: stream, lifetime: loop.ctx, loop: loop}
		deliver := func() error {
			msg, err := client.GetMessage(t.Context(), 0, 1)
			if err != nil {
				return err
			}
			return client.DeleteMessage(t.Context(), msg.MessageID)
		}
		must(t, errors.Is(deliver(), lost), "lost acknowledgment was not reported")
		saved, err := store.read()
		noErr(t, err)
		must(t, saved.Leases[req.Runner].Local.JobStarted, "start was not durable at acknowledgment")
		confirmed, probe := c.busyConfirmedAt[req.Runner], c.localProbeAfter[req.Runner]
		time.Sleep(time.Minute)
		c.save = func(*state) error { return errors.New("duplicate write") }
		stream.delete = nil
		noErr(t, deliver())
		noErr(t, loop.HandleJobStarted(t.Context(), job))
		must(t, c.busyConfirmedAt[req.Runner] == confirmed && c.localProbeAfter[req.Runner] == probe, "duplicate start extended authorization")
	})
}

func TestSDKCloseSessionClassifiesRealSDKResponses(t *testing.T) {
	for _, tc := range []struct {
		name      string
		status    int
		body      string
		wantClear bool
	}{
		{name: "real-404-clears", status: http.StatusNotFound, body: `{"message":"session not found"}`, wantClear: true},
		{name: "real-500-with-404-body-retains", status: http.StatusInternalServerError, body: `unexpected status code 404 Not Found status="404 Not Found"`, wantClear: false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			auth := sdkAuthentication(t)
			owner := uuid.NewString()
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if status, body := auth(r, "http://"+r.Host+"/"); status != 0 {
					w.WriteHeader(status)
					io.WriteString(w, body)
					return
				}
				switch {
				case r.Method == http.MethodPost && r.URL.Path == "/_apis/runtime/runnerscalesets/7/sessions":
					_ = json.NewEncoder(w).Encode(scaleset.RunnerScaleSetSession{
						SessionID: uuid.New(), OwnerName: owner,
						MessageQueueURL: "http://" + r.Host + "/messages", MessageQueueAccessToken: "test-session-token",
					})
				case r.Method == http.MethodDelete && strings.HasPrefix(r.URL.Path, "/_apis/runtime/runnerscalesets/7/sessions/"):
					w.Header().Set("Content-Type", "text/plain")
					w.WriteHeader(tc.status)
					io.WriteString(w, tc.body)
				default:
					t.Errorf("unexpected SDK request %s %s", r.Method, r.URL.Path)
					w.WriteHeader(http.StatusBadRequest)
				}
			}))
			defer server.Close()
			client, err := newScaleSetClient(server.URL+"/owner/repo", "test-pat")
			noErr(t, err)
			session, err := client.MessageSessionClient(t.Context(), 7, owner)
			noErr(t, err)
			p := &platformCoordinator{session: session}
			err = p.closeSession(t.Context())
			if tc.wantClear {
				if err != nil || p.session != nil {
					t.Fatalf("expected real 404 to clear session: err=%v session=%v", err, p.session)
				}
			} else if err == nil || p.session == nil {
				t.Fatalf("expected real 500 with 404 body to retain session: err=%v session=%v", err, p.session)
			}
		})
	}
}
