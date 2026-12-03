package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/nacl/box"
)

var runnerNamePattern = regexp.MustCompile(`^yieldd-bootstrap-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

type workflowRun struct {
	ID           int64  `json:"id"`
	Path         string `json:"path"`
	DisplayTitle string `json:"display_title"`
	Status       string `json:"status"`
	Conclusion   string `json:"conclusion"`
}

type apiError struct{ status int }

func (e *apiError) Error() string { return fmt.Sprintf("GitHub API returned HTTP %d", e.status) }

type rateLimitError struct {
	*apiError
	retryAt time.Time
}

func (e *rateLimitError) Unwrap() error { return e.apiError }

type missingWorkflowRun struct{ id int64 }

func (e *missingWorkflowRun) Error() string { return fmt.Sprintf("workflow run %d is missing", e.id) }

const maxRateLimitWait = time.Hour

func githubResponseError(response *http.Response) error {
	failure := &apiError{response.StatusCode}
	if failure.status != http.StatusForbidden && failure.status != http.StatusTooManyRequests {
		return failure
	}
	now := time.Now()
	var until time.Time
	if retry, err := strconv.ParseUint(response.Header.Get("Retry-After"), 10, 64); err == nil && retry > 0 {
		until = now.Add(time.Duration(min(retry, uint64(maxRateLimitWait/time.Second))) * time.Second)
	}
	exhausted := response.Header.Get("X-RateLimit-Remaining") == "0"
	if exhausted {
		if reset, err := strconv.ParseInt(response.Header.Get("X-RateLimit-Reset"), 10, 64); err == nil {
			deadline := time.Unix(min(reset, now.Add(maxRateLimitWait).Unix()), 0)
			if deadline.After(now) && deadline.After(until) {
				until = deadline
			}
		}
	}
	if failure.status == http.StatusForbidden && !exhausted && until.IsZero() {
		var body struct{ Message string }
		if json.NewDecoder(io.LimitReader(response.Body, 8192)).Decode(&body) != nil {
			return failure
		}
		msg := strings.ToLower(body.Message)
		if !strings.Contains(msg, "secondary rate limit") && !strings.Contains(msg, "api rate limit exceeded") {
			return failure
		}
	}
	if until.IsZero() {
		until = now.Add(time.Minute)
	}
	return &rateLimitError{failure, until}
}

func hasHTTPStatus(err error, status int) bool {
	var e *apiError
	return errors.As(err, &e) && e.status == status
}

// Only explicit client rejections prove no workflow was queued; timeouts, redirects, 5xx, and invalid 2xx responses stay ambiguous.
func dispatchRejected(err error) bool {
	var e *apiError
	if !errors.As(err, &e) {
		return false
	}
	switch e.status {
	case http.StatusBadRequest, http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound, http.StatusUnprocessableEntity, http.StatusTooManyRequests:
		return true
	default:
		return false
	}
}

// RoundTripper may close or read a body asynchronously. Seal it before deciding
// that no payload was supplied; once any bytes were read, delivery is uncertain.
type requestPayload struct {
	mu               sync.Mutex
	reader           *bytes.Reader
	closed, consumed bool
}

func (p *requestPayload) Read(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0, io.ErrClosedPipe
	}
	n, err := p.reader.Read(b)
	if n > 0 {
		p.consumed = true
	}
	return n, err
}

func (p *requestPayload) Close() error { p.closeUnread(); return nil }

func (p *requestPayload) closeUnread() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closed = true
	return !p.consumed
}

type requestNotSent struct{ cause error }

func (e *requestNotSent) Error() string { return e.cause.Error() }
func (e *requestNotSent) Unwrap() error { return e.cause }

type githubAPI struct {
	client                      *http.Client
	base, token, infrastructure string
}

func (g *githubAPI) request(ctx context.Context, method, path string, body, output any) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	var data []byte
	if body != nil {
		var err error
		if data, err = json.Marshal(body); err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, g.base+path, bytes.NewReader(data))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+g.token)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	req.Header.Set("Content-Type", "application/json")
	var payload *requestPayload
	if len(data) > 0 {
		payload = &requestPayload{reader: bytes.NewReader(data)}
		req.Body, req.GetBody = payload, nil
	}
	resp, err := g.client.Do(req)
	unread := payload != nil && payload.closeUnread()
	if err != nil {
		if unread {
			return &requestNotSent{fmt.Errorf("GitHub request payload was not sent: %w", err)}
		}
		return fmt.Errorf("GitHub request failed: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return githubResponseError(resp)
	}
	if output == nil {
		return nil
	}
	data, err = io.ReadAll(io.LimitReader(resp.Body, (2<<20)+1))
	if err != nil {
		return err
	}
	if len(data) > 2<<20 {
		return errors.New("GitHub response exceeded size limit")
	}
	if json.Unmarshal(data, output) != nil {
		return errors.New("invalid GitHub response")
	}
	return nil
}

func (g *githubAPI) path(suffix string) string {
	return "/repos/" + g.infrastructure + "/actions/" + suffix
}

// Private repositories can mask lost access with 404. Require a valid listing before treating an item as absent.
func confirmAbsent[L, T any](g *githubAPI, ctx context.Context, listPath, accessKind, itemKind, action string,
	items func(*L) *[]T, matches func(T) bool) error {
	var listing L
	if err := g.request(ctx, "GET", listPath, nil, &listing); err != nil {
		return fmt.Errorf("verify %s access: %w", accessKind, err)
	}
	list := items(&listing)
	if list == nil {
		return fmt.Errorf("invalid %s listing while verifying access", itemKind)
	}
	for _, item := range *list {
		if matches(item) {
			return fmt.Errorf("%s lookup and listing disagree; retry %s", itemKind, action)
		}
	}
	return nil
}

func (g *githubAPI) putSecret(ctx context.Context, name, value string) error {
	var key struct {
		ID  string `json:"key_id"`
		Key string `json:"key"`
	}
	if err := g.request(ctx, "GET", g.path("secrets/public-key"), nil, &key); err != nil {
		return err
	}
	decoded, err := base64.StdEncoding.DecodeString(key.Key)
	if err != nil || len(decoded) != 32 || key.ID == "" {
		return errors.New("invalid GitHub secret encryption key")
	}
	var public [32]byte
	copy(public[:], decoded)
	encrypted, err := box.SealAnonymous(nil, []byte(value), &public, rand.Reader)
	if err != nil {
		return err
	}
	return g.request(ctx, "PUT", g.path("secrets/"+name), struct {
		KeyID string `json:"key_id"`
		Value string `json:"encrypted_value"`
	}{key.ID, base64.StdEncoding.EncodeToString(encrypted)}, nil)
}

func (g *githubAPI) deleteSecret(ctx context.Context, name string) error {
	err := g.request(ctx, "DELETE", g.path("secrets/"+name), nil, nil)
	if !hasHTTPStatus(err, http.StatusNotFound) {
		return err
	}
	if err := g.request(ctx, "GET", g.path("secrets/"+name), nil, nil); err == nil {
		return errors.New("secret still exists after deletion returned 404; restore Secrets write access and retry cleanup")
	} else if !hasHTTPStatus(err, http.StatusNotFound) {
		return fmt.Errorf("verify secret absence: %w", err)
	}
	type item struct {
		Name string `json:"name"`
	}
	type listing struct {
		Secrets *[]item `json:"secrets"`
	}
	return confirmAbsent(g, ctx, g.path("secrets?per_page=1"), "Secrets", "secret", "cleanup",
		func(l *listing) *[]item { return l.Secrets }, func(s item) bool { return s.Name == name })
}

func (g *githubAPI) dispatch(ctx context.Context, l *lease, fallback string) (int64, error) {
	var result struct {
		RunID int64 `json:"workflow_run_id"`
	}
	err := g.request(ctx, "POST", g.path("workflows/runner-bootstrap.yml/dispatches"), struct {
		Ref              string            `json:"ref"`
		Inputs           map[string]string `json:"inputs"`
		ReturnRunDetails bool              `json:"return_run_details"`
	}{"main", map[string]string{"runner-name": l.Name, "fallback-runner": fallback}, true}, &result)
	if err != nil {
		return 0, err
	}
	if result.RunID <= 0 {
		return 0, errors.New("dispatch response lacks a valid workflow run ID")
	}
	return result.RunID, nil
}

func (g *githubAPI) findRun(ctx context.Context, l *lease) (*workflowRun, error) {
	var match *workflowRun
	for page := 1; page <= 10; page++ {
		var result struct {
			Runs []workflowRun `json:"workflow_runs"`
		}
		query := url.Values{"event": {"workflow_dispatch"}, "branch": {"main"}, "per_page": {"100"}, "page": {fmt.Sprint(page)}}
		if err := g.request(ctx, "GET", g.path("workflows/runner-bootstrap.yml/runs?")+query.Encode(), nil, &result); err != nil {
			return nil, err
		}
		for _, run := range result.Runs {
			if run.DisplayTitle != "Bootstrap "+l.Name {
				continue
			}
			if run.ID <= 0 {
				return nil, errors.New("bootstrap run search returned an invalid workflow run ID")
			}
			if match != nil && match.ID != run.ID {
				return nil, errors.New("multiple bootstrap runs match the provisioning lease")
			}
			match = &run
		}
		if len(result.Runs) < 100 {
			return match, nil
		}
	}
	if match != nil {
		return match, nil
	}
	return nil, errors.New("bootstrap run search exceeded its page limit")
}

func (g *githubAPI) getRun(ctx context.Context, id int64) (*workflowRun, error) {
	var run workflowRun
	err := g.request(ctx, "GET", g.path(fmt.Sprintf("runs/%d", id)), nil, &run)
	if hasHTTPStatus(err, http.StatusNotFound) {
		type listing struct {
			Runs *[]workflowRun `json:"workflow_runs"`
		}
		if err := confirmAbsent(g, ctx, g.path("runs?per_page=1"), "workflow", "workflow", "reconciliation",
			func(l *listing) *[]workflowRun { return l.Runs }, func(r workflowRun) bool { return r.ID == id }); err != nil {
			return nil, err
		}
		return nil, &missingWorkflowRun{id}
	}
	if err != nil {
		return nil, err
	}
	if run.Path != ".github/workflows/runner-bootstrap.yml" {
		return nil, fmt.Errorf("%w: run %d does not belong to runner-bootstrap.yml", bootstrapIdentityMismatch, id)
	}
	return &run, nil
}

func (g *githubAPI) cancelRun(ctx context.Context, id int64) error {
	return g.request(ctx, "POST", g.path(fmt.Sprintf("runs/%d/cancel", id)), nil, nil)
}

func (g *githubAPI) runnerBusy(ctx context.Context, repository string, id int) (bool, error) {
	var runner struct {
		ID   int   `json:"id"`
		Busy *bool `json:"busy"`
	}
	err := g.request(ctx, "GET", fmt.Sprintf("/repos/%s/actions/runners/%d", repository, id), nil, &runner)
	if hasHTTPStatus(err, http.StatusNotFound) {
		type item struct {
			ID int `json:"id"`
		}
		type listing struct {
			Runners *[]item `json:"runners"`
		}
		return false, confirmAbsent(g, ctx, fmt.Sprintf("/repos/%s/actions/runners?per_page=1", repository), "runner", "runner", "cleanup",
			func(l *listing) *[]item { return l.Runners }, func(r item) bool { return r.ID == id })
	}
	if err != nil {
		return false, err
	}
	if runner.ID != id || runner.Busy == nil {
		return false, errors.New("invalid runner status response; cleanup refused")
	}
	return *runner.Busy, nil
}
