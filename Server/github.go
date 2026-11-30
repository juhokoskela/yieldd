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

type rateLimitError struct {
	*apiError
	retryAt time.Time
}

func (e *rateLimitError) Unwrap() error { return e.apiError }

const maxRateLimitWait = time.Hour

func githubResponseError(response *http.Response) error {
	failure := &apiError{response.StatusCode}
	if failure.status != http.StatusForbidden && failure.status != http.StatusTooManyRequests {
		return failure
	}
	now := time.Now()
	var until time.Time
	retry, parseErr := strconv.ParseUint(response.Header.Get("Retry-After"), 10, 64)
	if parseErr == nil && retry > 0 {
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
		message := strings.ToLower(body.Message)
		if !strings.Contains(message, "secondary rate limit") && !strings.Contains(message, "api rate limit exceeded") {
			return failure
		}
	}
	if until.IsZero() {
		until = now.Add(time.Minute)
	}
	return &rateLimitError{failure, until}
}

type missingWorkflowRun struct{ id int64 }

func (e *missingWorkflowRun) Error() string { return fmt.Sprintf("workflow run %d is missing", e.id) }

func (e *apiError) Error() string { return fmt.Sprintf("GitHub API returned HTTP %d", e.status) }

func hasHTTPStatus(err error, status int) bool {
	var e *apiError
	return errors.As(err, &e) && e.status == status
}

func dispatchRejected(err error) bool {
	var e *apiError
	if !errors.As(err, &e) {
		return false
	}
	// Only explicit client rejections establish that no workflow was queued.
	// Timeouts, redirects, server failures, and invalid success responses remain ambiguous.
	switch e.status {
	case http.StatusBadRequest, http.StatusUnauthorized, http.StatusForbidden, http.StatusNotFound, http.StatusUnprocessableEntity, http.StatusTooManyRequests:
		return true
	default:
		return false
	}
}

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
		data, err = json.Marshal(body)
		if err != nil {
			return err
		}
	}
	request, err := http.NewRequestWithContext(ctx, method, g.base+path, bytes.NewReader(data))
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+g.token)
	request.Header.Set("Accept", "application/vnd.github+json")
	request.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	request.Header.Set("Content-Type", "application/json")
	var payload *requestPayload
	if len(data) > 0 {
		payload = &requestPayload{reader: bytes.NewReader(data)}
		request.Body = payload
		request.GetBody = nil
	}
	response, err := g.client.Do(request)
	unread := payload != nil && payload.closeUnread()
	if err != nil {
		if unread {
			return &requestNotSent{fmt.Errorf("GitHub request payload was not sent: %w", err)}
		}
		return fmt.Errorf("GitHub request failed: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return githubResponseError(response)
	}
	if output == nil {
		return nil
	}
	data, err = io.ReadAll(io.LimitReader(response.Body, (2<<20)+1))
	if err != nil {
		return err
	}
	if len(data) > 2<<20 {
		return errors.New("GitHub response exceeded size limit")
	}
	if err := json.Unmarshal(data, output); err != nil {
		return errors.New("invalid GitHub response")
	}
	return nil
}

func (g *githubAPI) path(suffix string) string {
	return "/repos/" + g.infrastructure + "/actions/" + suffix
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
	var listing struct {
		Secrets *[]struct {
			Name string `json:"name"`
		} `json:"secrets"`
	}
	if err := g.request(ctx, "GET", g.path("secrets?per_page=1"), nil, &listing); err != nil {
		return fmt.Errorf("verify Secrets access: %w", err)
	}
	if listing.Secrets == nil {
		return errors.New("invalid secret listing while verifying access")
	}
	for _, secret := range *listing.Secrets {
		if secret.Name == name {
			return errors.New("secret lookup and listing disagree; retry cleanup")
		}
	}
	return nil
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
		err := g.request(ctx, "GET", g.path("workflows/runner-bootstrap.yml/runs?")+query.Encode(), nil, &result)
		if err != nil {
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
		// A private repository can mask lost access with 404. Require a successful
		// Actions listing before classifying the individual run as missing.
		var listing struct {
			Runs *[]workflowRun `json:"workflow_runs"`
		}
		if err := g.request(ctx, "GET", g.path("runs?per_page=1"), nil, &listing); err != nil {
			return nil, fmt.Errorf("verify workflow access: %w", err)
		}
		if listing.Runs == nil {
			return nil, errors.New("invalid workflow listing while verifying access")
		}
		for _, listed := range *listing.Runs {
			if listed.ID == id {
				return nil, errors.New("workflow lookup and listing disagree; retry reconciliation")
			}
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
		var listing struct {
			Runners *[]struct {
				ID int `json:"id"`
			} `json:"runners"`
		}
		if err := g.request(ctx, "GET", fmt.Sprintf("/repos/%s/actions/runners?per_page=1", repository), nil, &listing); err != nil {
			return false, fmt.Errorf("verify runner access: %w", err)
		}
		if listing.Runners == nil {
			return false, errors.New("invalid runner listing while verifying access")
		}
		for _, listed := range *listing.Runners {
			if listed.ID == id {
				return false, errors.New("runner lookup and listing disagree; retry cleanup")
			}
		}
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if runner.ID != id || runner.Busy == nil {
		return false, errors.New("invalid runner status response; cleanup refused")
	}
	return *runner.Busy, nil
}
