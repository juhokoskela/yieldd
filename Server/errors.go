package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"time"
)

var runnerStillBusy = errors.New("runner is still busy; cleanup obligation retained")

func transientFailure(err error) bool { return !isJournalWrite(err) && allCauses(err, transientCause) }

func transientCause(err error) bool {
	if err == context.DeadlineExceeded || err == io.EOF || err == runnerStillBusy {
		return true
	}
	if _, ok := err.(net.Error); ok {
		return true
	}
	if _, ok := err.(*rateLimitError); ok {
		return true
	}
	api, ok := err.(*apiError)
	return ok && (api.status == 429 || api.status >= 500)
}

func allCauses(err error, matches func(error) bool) bool {
	if err == nil {
		return false
	}
	if matches(err) {
		return true
	}
	switch e := err.(type) {
	case interface{ Unwrap() []error }:
		causes := e.Unwrap()
		if len(causes) == 0 {
			return false
		}
		for _, cause := range causes {
			if !allCauses(cause, matches) {
				return false
			}
		}
		return true
	case interface{ Unwrap() error }:
		return allCauses(e.Unwrap(), matches)
	default:
		return false
	}
}

func onlyCancellation(err error) bool {
	return !isJournalWrite(err) && allCauses(err, func(err error) bool { return err == context.Canceled })
}

// SDK errors can contain credential-bearing response bodies. Keep their identity, not their text.
type sdkError struct {
	operation string
	cause     error
}

func (e *sdkError) Error() string {
	return fmt.Sprintf("Scale Set API %s failed: %s (response details withheld)", e.operation, failureKind(e.cause))
}
func (e *sdkError) Unwrap() error { return e.cause }

func failureKind(err error) string {
	var syntax *json.SyntaxError
	var shape *json.UnmarshalTypeError
	var network net.Error
	switch {
	case errors.Is(err, context.Canceled):
		return "request canceled"
	case errors.Is(err, context.DeadlineExceeded):
		return "request timed out"
	case errors.As(err, &network):
		if network.Timeout() {
			return "request timed out"
		}
		return "request did not complete"
	case errors.Is(err, io.EOF):
		return "empty response"
	case errors.Is(err, io.ErrUnexpectedEOF):
		return "incomplete response"
	case errors.As(err, &syntax) || errors.As(err, &shape):
		return "invalid response"
	default:
		return "unclassified error"
	}
}

type callbackError struct{ cause error }

func (e *callbackError) Error() string { return e.cause.Error() }
func (e *callbackError) Unwrap() error { return e.cause }

type temporaryStatusError struct{ cause error }

func (e *temporaryStatusError) Error() string { return e.cause.Error() }
func (e *temporaryStatusError) Unwrap() error { return e.cause }

func identityMismatch(l *lease, run *workflowRun) error {
	var observed workflowRun
	if run != nil {
		observed = *run
	}
	status := "unexpected"
	switch observed.Status {
	case "":
		status = "missing"
	case "queued", "requested", "waiting", "pending", "in_progress", "completed", "action_required":
		status = observed.Status
	}
	// Only echo titles matching our own bootstrap pattern so unrelated workflow titles cannot leak arbitrary input or credentials.
	title := "unexpected"
	if observed.DisplayTitle == "" {
		title = "missing"
	} else if runner, ok := strings.CutPrefix(observed.DisplayTitle, "Bootstrap "); ok && runnerNamePattern.MatchString(runner) {
		title = observed.DisplayTitle
	}
	return fmt.Errorf("%w: runner=%s expected_run=%d observed_run=%d status=%s title=%s", bootstrapIdentityMismatch, l.Name, l.RunID, observed.ID, status, title)
}

func statusReadError(err error) error {
	if !errors.Is(err, context.Canceled) && !isJournalWrite(err) && allCauses(err, func(cause error) bool {
		return transientCause(cause) || cause == io.ErrUnexpectedEOF
	}) {
		return &temporaryStatusError{err}
	}
	return err
}

func retryableBootstrapVerification(err error) bool {
	_, retry := bootstrapVerificationRetry(err)
	return retry
}

func bootstrapVerificationRetry(err error) (time.Time, bool) {
	var retryAt time.Time
	retry := !isJournalWrite(err) && allCauses(err, func(err error) bool {
		temporary, ok := err.(*temporaryStatusError)
		if !ok {
			return err == bootstrapIdentityMismatch
		}
		var limited *rateLimitError
		if errors.As(temporary, &limited) && limited.retryAt.After(retryAt) {
			retryAt = limited.retryAt
		}
		return true
	})
	return retryAt, retry
}

func waitForRetry(ctx context.Context, delay time.Duration) error {
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

func nextBackoff(previous, base, maximum time.Duration) time.Duration {
	return min(max(base, previous*2), maximum)
}

func decodeStrictJSON(r io.Reader, dst any) (trailing bool, err error) {
	dec := json.NewDecoder(r)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return false, err
	}
	if dec.Decode(new(any)) != io.EOF {
		return true, errors.New("unexpected trailing JSON data")
	}
	return false, nil
}
