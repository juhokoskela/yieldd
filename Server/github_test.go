package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/nacl/box"
)

const fixtureRunner = "yieldd-bootstrap-01234567-89ab-cdef-0123-456789abcdef"

func testAPI(t *testing.T, handler http.HandlerFunc) *githubAPI {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	client := server.Client()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	return &githubAPI{base: server.URL, token: "server-only-token", infrastructure: "example/infrastructure", client: client}
}

func TestCredentialAndDispatchHTTPContract(t *testing.T) {
	public, private, err := box.GenerateKey(rand.Reader)
	noErr(t, err)
	l := &lease{Name: fixtureRunner, Created: time.Now()}
	must(t, l.secretName() == "YIELDD_JIT_0123456789ABCDEF0123456789ABCDEF", l.secretName())
	var methods []string
	api := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
		methods = append(methods, r.Method)
		if r.Header.Get("Authorization") != "Bearer server-only-token" {
			t.Errorf("missing auth: %q", r.Header.Get("Authorization"))
		}
		switch r.Method {
		case "GET":
			if r.URL.Path != "/repos/example/infrastructure/actions/secrets/public-key" {
				t.Errorf("unexpected GET path: %s", r.URL.Path)
			}
			_ = json.NewEncoder(w).Encode(map[string]string{"key_id": "key-1", "key": base64.StdEncoding.EncodeToString(public[:])})
		case "PUT":
			if r.URL.Path != "/repos/example/infrastructure/actions/secrets/"+l.secretName() {
				t.Errorf("unexpected PUT path: %s", r.URL.Path)
			}
			var body struct {
				KeyID string `json:"key_id"`
				Value string `json:"encrypted_value"`
			}
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
				t.Errorf("decode PUT body: %v", err)
			} else if enc, err := base64.StdEncoding.DecodeString(body.Value); err != nil {
				t.Errorf("decode sealed value: %v", err)
			} else if plain, ok := box.OpenAnonymous(nil, enc, public, private); !ok || string(plain) != "private-jit" || body.KeyID != "key-1" {
				t.Errorf("invalid sealed credential: ok=%v key=%q", ok, body.KeyID)
			}
			w.WriteHeader(201)
		case "POST":
			if r.URL.Path != "/repos/example/infrastructure/actions/workflows/runner-bootstrap.yml/dispatches" {
				t.Errorf("unexpected POST path: %s", r.URL.Path)
			}
			data, _ := io.ReadAll(r.Body)
			var body struct {
				Ref              string
				Inputs           map[string]string
				ReturnRunDetails bool `json:"return_run_details"`
			}
			if err := json.Unmarshal(data, &body); err != nil || body.Ref != "main" || !body.ReturnRunDetails || len(body.Inputs) != 2 || body.Inputs["runner-name"] != l.Name || body.Inputs["fallback-runner"] != `["self-hosted","disposable"]` {
				t.Errorf("invalid dispatch body: %s (err=%v)", string(data), err)
			}
			if strings.Contains(string(data), "private-jit") || strings.Contains(string(data), "server-only-token") {
				t.Errorf("credential exposed in dispatch body")
			}
			fmt.Fprint(w, `{"workflow_run_id":99,"run_url":"https://api.github.com/repos/example/infrastructure/actions/runs/99","html_url":"https://github.com/example/infrastructure/actions/runs/99"}`)
		case "DELETE":
			if r.URL.Path != "/repos/example/infrastructure/actions/secrets/"+l.secretName() {
				t.Errorf("unexpected DELETE path: %s", r.URL.Path)
			}
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Error(r.Method)
		}
	})
	noErr(t, api.putSecret(t.Context(), l.secretName(), "private-jit"))
	id, err := api.dispatch(t.Context(), l, `["self-hosted","disposable"]`)
	must(t, err == nil && id == 99, id, err)
	noErr(t, api.deleteSecret(t.Context(), l.secretName()))
	must(t, strings.Join(methods, ",") == "GET,PUT,POST,DELETE", methods)
}

func TestDispatchBehaviorAndRateLimits(t *testing.T) {
	for _, status := range []int{302, 429, 503} {
		t.Run(fmt.Sprintf("no_retry_redirect/%d", status), func(t *testing.T) {
			calls := 0
			api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) {
				calls++
				w.Header().Set("Location", "/redirect")
				w.Header().Set("Retry-After", "0")
				w.WriteHeader(status)
				fmt.Fprint(w, "private-jit server-only-token")
			})
			_, err := api.dispatch(t.Context(), &lease{Name: fixtureRunner}, `"ubuntu-24.04"`)
			must(t, err != nil && calls == 1 && !strings.Contains(err.Error(), "private-jit") && !strings.Contains(err.Error(), "server-only-token"), calls, err)
		})
	}
	for _, tc := range []struct {
		status   int
		rejected bool
	}{
		{400, true}, {401, true}, {403, true}, {404, true}, {422, true}, {429, true},
		{302, false}, {408, false}, {499, false}, {500, false}, {502, false}, {503, false}, {504, false},
	} {
		api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(tc.status) })
		id, err := api.dispatch(t.Context(), &lease{Name: fixtureRunner}, testConfig.Fallback)
		must(t, err != nil && id == 0 && dispatchRejected(fmt.Errorf("dispatch: %w", err)) == tc.rejected, tc.status, id, err)
	}
	for _, err := range []error{context.Canceled, context.DeadlineExceeded, io.ErrUnexpectedEOF} {
		must(t, !dispatchRejected(err), err)
	}
	for _, body := range []string{"", `{}`, `null`, `{"workflow_run_id":0}`, `{"workflow_run_id":-1}`, `{"workflow_run_id":"99"}`, `{"workflow_run_id":99`} {
		api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, body) })
		id, err := api.dispatch(t.Context(), &lease{Name: fixtureRunner}, testConfig.Fallback)
		must(t, err != nil && id == 0 && !dispatchRejected(err), body, id, err)
	}
	reset := time.Now().Add(3 * time.Minute)
	for _, tc := range []struct {
		name    string
		status  int
		headers map[string]string
		message string
		minimum time.Duration
	}{
		{"primary", 403, map[string]string{"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": fmt.Sprint(reset.Unix())}, "", 2 * time.Minute},
		{"secondary", 403, nil, "You have exceeded a secondary rate limit.", time.Minute},
		{"no headers", 429, nil, "", time.Minute},
		{"retry-after", 429, map[string]string{"Retry-After": "150"}, "", 150 * time.Second},
		{"zero forbidden", 403, map[string]string{"Retry-After": "0"}, "Permission denied", 0},
		{"zero throttled", 429, map[string]string{"Retry-After": "0"}, "", time.Minute},
		{"large delay", 403, map[string]string{"Retry-After": "999999999999"}, "", time.Hour},
		{"unsigned max", 429, map[string]string{"Retry-After": "18446744073709551615"}, "", time.Hour},
		{"far future reset", 403, map[string]string{"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "9223372036854775807"}, "", time.Hour - time.Second},
		{"zero reset", 403, map[string]string{"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "0"}, "", time.Minute},
		{"past reset", 429, map[string]string{"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": fmt.Sprint(time.Now().Add(-time.Minute).Unix())}, "", time.Minute},
		{"permissions", 403, nil, "Resource not accessible by integration", 0},
	} {
		t.Run("rate_limit/"+tc.name, func(t *testing.T) {
			api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) {
				for k, v := range tc.headers {
					w.Header().Set(k, v)
				}
				w.WriteHeader(tc.status)
				_ = json.NewEncoder(w).Encode(map[string]string{"message": tc.message})
			})
			before := time.Now()
			_, err := api.dispatch(t.Context(), &lease{Name: fixtureRunner}, "linux")
			var limited *rateLimitError
			must(t, dispatchRejected(err) && errors.As(err, &limited) == (tc.minimum != 0), err)
			if limited != nil {
				must(t, !limited.retryAt.Before(before.Add(tc.minimum)) && !limited.retryAt.After(time.Now().Add(maxRateLimitWait)), limited.retryAt)
				c, w, _ := concurrentFixture(t, 0)
				w.dispatchErr = err
				mustDemand(t, c, 1)
				must(t, !c.hostedDisabled && !c.hostedRetryAt().Before(limited.retryAt) && len(c.state.Leases) == 0, "rate limit deadline lost")
			}
		})
	}
}

func TestSecretRunnerAbsenceAndRunSearch(t *testing.T) {
	for _, mode := range []string{"deleted", "absent", "read-only", "access-lost", "still-listed", "invalid-list", "malformed-type"} {
		t.Run("secret/"+mode, func(t *testing.T) {
			calls := 0
			api := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
				calls++
				if r.Method == "DELETE" {
					if r.URL.Path != "/repos/example/infrastructure/actions/secrets/TEST_SECRET" {
						t.Errorf("unexpected DELETE path: %s", r.URL.Path)
					}
					if mode == "deleted" {
						w.WriteHeader(http.StatusNoContent)
					} else {
						w.WriteHeader(http.StatusNotFound)
					}
					return
				}
				if mode == "access-lost" {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				if r.URL.Path == "/repos/example/infrastructure/actions/secrets/TEST_SECRET" {
					if mode == "read-only" {
						fmt.Fprint(w, `{"name":"TEST_SECRET"}`)
					} else {
						w.WriteHeader(http.StatusNotFound)
					}
					return
				}
				if r.URL.Path != "/repos/example/infrastructure/actions/secrets" {
					t.Errorf("unexpected secret listing path: %s", r.URL.Path)
				}
				bodies := map[string]string{
					"absent":         `{"secrets":[]}`,
					"still-listed":   `{"secrets":[{"name":"TEST_SECRET"}]}`,
					"invalid-list":   `{}`,
					"malformed-type": `{"secrets":[{"name":123}]}`,
				}
				fmt.Fprint(w, bodies[mode])
			})
			err := api.deleteSecret(t.Context(), "TEST_SECRET")
			must(t, (err == nil) == (mode == "deleted" || mode == "absent") && (mode != "deleted" || calls == 1), mode, calls, err)
		})
	}
	for _, tc := range []struct {
		body        string
		status      int
		busy, fails bool
	}{
		{`{"id":7,"busy":true}`, 200, true, false}, {`{"id":7,"busy":false}`, 200, false, false},
		{`{}`, 200, false, true}, {`{"id":8,"busy":false}`, 200, false, true},
		{`{"id":7,"busy":null}`, 200, false, true}, {``, 404, false, true}, {``, 403, false, true},
	} {
		api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(tc.status); fmt.Fprint(w, tc.body) })
		busy, err := api.runnerBusy(t.Context(), "example/application", 7)
		must(t, (err != nil) == tc.fails && busy == tc.busy, tc, busy, err)
	}
	for _, mode := range []string{"absent", "access-lost", "still-listed", "invalid-list", "malformed-type"} {
		api := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/repos/example/application/actions/runners/7" || mode == "access-lost" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			if r.URL.Path != "/repos/example/application/actions/runners" {
				t.Errorf("unexpected runner listing path: %s", r.URL.Path)
			}
			bodies := map[string]string{
				"absent":         `{"runners":[]}`,
				"still-listed":   `{"runners":[{"id":7,"busy":true}]}`,
				"invalid-list":   `{}`,
				"malformed-type": `{"runners":[{"id":"7"}]}`,
			}
			fmt.Fprint(w, bodies[mode])
		})
		busy, err := api.runnerBusy(t.Context(), "example/application", 7)
		must(t, !busy && (err == nil) == (mode == "absent"), mode, busy, err)
	}
	for _, mode := range []string{"absent", "still-listed", "invalid-list", "malformed-type"} {
		api := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/repos/example/infrastructure/actions/runs/7" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			if r.URL.Path != "/repos/example/infrastructure/actions/runs" {
				t.Errorf("unexpected workflow listing path: %s", r.URL.Path)
			}
			bodies := map[string]string{
				"absent":         `{"workflow_runs":[]}`,
				"still-listed":   `{"workflow_runs":[{"id":7}]}`,
				"invalid-list":   `{}`,
				"malformed-type": `{"workflow_runs":[{"id":"7"}]}`,
			}
			fmt.Fprint(w, bodies[mode])
		})
		run, err := api.getRun(t.Context(), 7)
		var missing *missingWorkflowRun
		must(t, run == nil && err != nil && errors.As(err, &missing) == (mode == "absent"), mode, run, err)
	}
	api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, strings.Repeat(" ", (2<<20)+1)) })
	_, err := api.getRun(t.Context(), 7)
	must(t, err != nil && strings.Contains(err.Error(), "size limit"), err)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	_, err = api.dispatch(ctx, &lease{Name: fixtureRunner}, `"ubuntu-24.04"`)
	must(t, errors.Is(err, context.Canceled), err)

	for _, duplicate := range []bool{false, true} {
		t.Run(fmt.Sprintf("paginate/dup=%v", duplicate), func(t *testing.T) {
			calls := 0
			api := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
				calls++
				if r.URL.Query().Get("event") != "workflow_dispatch" || r.URL.Query().Get("branch") != "main" || r.URL.Query().Has("created") {
					t.Errorf("unexpected query: %s", r.URL.RawQuery)
				}
				runs := []workflowRun{{ID: 99, DisplayTitle: "Bootstrap " + fixtureRunner, Status: "queued"}}
				if r.URL.Query().Get("page") == "1" {
					runs = make([]workflowRun, 100)
					if duplicate {
						runs[0] = workflowRun{ID: 98, DisplayTitle: "Bootstrap " + fixtureRunner}
					}
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"workflow_runs": runs})
			})
			run, err := api.findRun(t.Context(), &lease{Name: fixtureRunner, Created: time.Now()})
			must(t, calls == 2 && ((duplicate && err != nil) || (!duplicate && err == nil && run != nil && run.ID == 99)), calls, run, err)
		})
	}
	for _, id := range []int64{0, -1} {
		api := testAPI(t, func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprintf(w, `{"workflow_runs":[{"id":%d,"display_title":"Bootstrap %s"}]}`, id, fixtureRunner)
		})
		run, err := api.findRun(t.Context(), &lease{Name: fixtureRunner})
		must(t, err != nil && run == nil, id, run, err)
	}
	run, err := testAPI(t, func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, `{"workflow_runs":[{"id":99,"display_title":"Runner bootstrap prototype","status":"completed","conclusion":"startup_failure"}]}`)
	}).findRun(t.Context(), &lease{Name: fixtureRunner})
	must(t, err == nil && run == nil, run, err)

	for _, path := range []string{".github/workflows/runner-bootstrap.yml", ".github/workflows/ci.yml", ""} {
		run, err := testAPI(t, func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprintf(w, `{"id":99,"path":%q,"display_title":"Runner bootstrap prototype","status":"completed","conclusion":"startup_failure"}`, path)
		}).getRun(t.Context(), 99)
		if path == ".github/workflows/runner-bootstrap.yml" {
			must(t, err == nil && run != nil && run.ID == 99 && run.Conclusion == "startup_failure", run, err)
		} else {
			must(t, errors.Is(err, bootstrapIdentityMismatch) && run == nil, path, run, err)
		}
	}
	serverTime := time.Date(2026, time.September, 15, 12, 0, 0, 0, time.UTC)
	for _, skew := range []time.Duration{-24 * time.Hour, 24 * time.Hour} {
		run, err := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Query().Has("created") {
				t.Errorf("clock-dependent search: %s", r.URL.RawQuery)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"workflow_runs": []workflowRun{{ID: 99, DisplayTitle: "Bootstrap " + fixtureRunner, Status: "completed", Conclusion: "success"}}})
		}).findRun(t.Context(), &lease{Name: fixtureRunner, Created: serverTime.Add(skew)})
		must(t, err == nil && run != nil && run.ID == 99, skew, run, err)
	}
	for _, matchPage := range []int{0, 1, 10} {
		calls := 0
		run, err := testAPI(t, func(w http.ResponseWriter, r *http.Request) {
			calls++
			if r.URL.Query().Get("page") != fmt.Sprint(calls) {
				t.Errorf("page did not advance: got %q want %d", r.URL.Query().Get("page"), calls)
			}
			runs := make([]workflowRun, 100)
			if calls == matchPage {
				runs[0] = workflowRun{ID: 99, DisplayTitle: "Bootstrap " + fixtureRunner, Status: "completed"}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"workflow_runs": runs})
		}).findRun(t.Context(), &lease{Name: fixtureRunner})
		must(t, calls == 10 && ((matchPage == 0 && err != nil && run == nil) || (matchPage != 0 && err == nil && run != nil && run.ID == 99)), matchPage, calls, run, err)
	}
}
