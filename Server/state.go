package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/google/uuid"
)

type lease struct {
	Name           string      `json:"name"`
	Created        time.Time   `json:"created"`
	RunnerID       int         `json:"runner_id,omitempty"`
	DispatchIntent bool        `json:"dispatch_intent,omitempty"`
	RunID          int64       `json:"run_id,omitempty"`
	CleanupIntent  bool        `json:"cleanup_intent,omitempty"`
	Conclusion     string      `json:"conclusion,omitempty"`
	Local          *localLease `json:"local,omitempty"`
}

func (l *lease) validateTransition(next *lease) error {
	if next == nil {
		return nil
	}
	if next.Name != l.Name || !next.Created.Equal(l.Created) ||
		(l.RunnerID != 0 && next.RunnerID != l.RunnerID) || (l.RunID != 0 && next.RunID != l.RunID) {
		return errors.New("assignment identity cannot change during a transition")
	}
	if (l.CleanupIntent && !next.CleanupIntent) || (l.DispatchIntent && !next.DispatchIntent) {
		return errors.New("persisted cleanup or dispatch intent cannot be revoked")
	}
	if l.Local == nil {
		if next.Local != nil {
			return errors.New("hosted assignment cannot become a local offer")
		}
		return nil
	}
	if next.Local == nil {
		if l.Local.Phase != localOffered && l.Local.Phase != localDeclined {
			return errors.New("accepted local assignment cannot become hosted provisioning")
		}
		return nil
	}
	prev, cur := l.Local, next.Local
	if prev.Slot != cur.Slot || prev.DeviceID != cur.DeviceID ||
		(prev.JobStarted && !cur.JobStarted) || (prev.JobCompleted && !cur.JobCompleted) ||
		(prev.Fenced && !cur.Fenced) || (prev.FenceIntent && !cur.FenceIntent && !cur.Fenced && !cur.JobStarted) ||
		(prev.WorkflowRunID != 0 && cur.WorkflowRunID != prev.WorkflowRunID) {
		return errors.New("local assignment identity and job progress cannot be reset")
	}
	if cur.Phase == prev.Phase ||
		(prev.Phase == localOffered && (cur.Phase == localDeclined || cur.Phase == localAccepted)) ||
		(prev.Phase == localAccepted && cur.Phase == localIssued) {
		return nil
	}
	return errors.New("invalid local assignment phase transition")
}

func (l lease) secretName() string {
	return "YIELDD_JIT_" + strings.ToUpper(strings.ReplaceAll(strings.TrimPrefix(l.Name, "yieldd-bootstrap-"), "-", ""))
}

type state struct {
	Config     config            `json:"config"`
	Owner      string            `json:"owner"`
	ScaleSetID int               `json:"scale_set_id"`
	Leases     map[string]*lease `json:"leases,omitempty"`
}

type stateStore struct {
	root    *os.Root
	lock    *os.File
	syncDir func(*os.File) error
}

const maximumStateBytes = 2 << 20

var previousVersionState = errors.New("single-assignment journal found; finish recovery with the previous coordinator version before upgrading; do not delete unresolved state")

func openStore(path string) (*stateStore, error) {
	if !filepath.IsAbs(path) {
		return nil, errors.New("state directory must be absolute")
	}
	if err := os.MkdirAll(path, 0o700); err != nil {
		return nil, err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || info.Mode().Perm()&0o077 != 0 {
		return nil, errors.New("state directory must be a private directory with mode 0700")
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, err
	}
	lock, err := root.OpenFile("coordinator.lock", os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		root.Close()
		return nil, err
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lock.Close()
		root.Close()
		return nil, fmt.Errorf("state directory is already in use: %w", err)
	}
	return &stateStore{root: root, lock: lock}, nil
}

func (s *stateStore) Close() error { return errors.Join(s.lock.Close(), s.root.Close()) }

func (p *platformCoordinator) loadState(c config, recoverOnly bool) (*state, error) {
	value, err := p.store.read()
	switch {
	case errors.Is(err, os.ErrNotExist):
		value = &state{Config: c, Owner: uuid.NewString()}
	case err != nil:
		return nil, err
	case value.Config.sameRoute(c):
		if !recoverOnly {
			p.startupJournalErr = p.store.dropOffers(value)
		}
		return value, nil
	default:
		if err := value.validateRouteChange(c); err != nil {
			return nil, err
		}
		value.Config = c
	}
	if err := p.store.save(value); err != nil {
		failure := &journalWriteError{err}
		if recoverOnly {
			return value, failure
		}
		p.startupJournalErr = failure
		p.pendingInitialSave = true
	}
	return value, nil
}

func (s *state) validateRouteChange(c config) error {
	old := s.Config
	if old.Repository != c.Repository || old.Platform != c.Platform || old.DeviceID != c.DeviceID {
		return errors.New("state belongs to a different configuration; finish recovery with the original identity and use a fresh state directory for the new one")
	}
	if len(s.Leases) > 0 || old.validate() != nil || c.validate() != nil {
		return errors.New("state belongs to a different configuration; recover with its original configuration")
	}
	return nil
}

func (s *stateStore) read() (*state, error) {
	file, err := s.root.Open("state.json")
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return nil, errors.New("state file must be private and regular")
	}
	if info.Size() > maximumStateBytes {
		return nil, errors.New("state file exceeded size limit")
	}
	var value state
	envelope := struct {
		*state
		PreviousLease json.RawMessage `json:"lease"`
	}{state: &value}
	if trailing, err := decodeStrictJSON(io.LimitReader(file, maximumStateBytes), &envelope); err != nil {
		if trailing {
			return nil, errors.New("unexpected trailing state data")
		}
		return nil, fmt.Errorf("read coordinator state: %w", err)
	}
	if envelope.PreviousLease != nil {
		return nil, previousVersionState
	}
	if _, err := uuid.Parse(value.Owner); err != nil {
		return nil, errors.New("invalid state owner")
	}
	if value.ScaleSetID < 0 || (len(value.Leases) != 0 && value.ScaleSetID == 0) {
		return nil, errors.New("invalid scale set identity")
	}
	if len(value.Leases) > maximumLeases {
		return nil, errors.New("too many saved assignments")
	}
	var slots [maximumAssignments]bool
	for name, l := range value.Leases {
		if l == nil || name != l.Name {
			return nil, errors.New("invalid assignment identity")
		}
		if value.Config.LocalOnly && l.Local == nil {
			return nil, errors.New("local-only queue contains a fallback lease")
		}
		if !runnerNamePattern.MatchString(l.Name) || l.Created.IsZero() || l.RunnerID < 0 || l.RunID < 0 || (l.RunID != 0 && !l.DispatchIntent) || (l.DispatchIntent && l.RunnerID == 0) || (l.Conclusion != "" && !l.CleanupIntent) {
			return nil, errors.New("invalid provisioning lease")
		}
		if err := l.validateLocal(value.Config.DeviceID); err != nil {
			return nil, err
		}
		if l.Local != nil {
			if slots[l.Local.Slot] {
				return nil, errors.New("multiple assignments occupy one worker slot")
			}
			slots[l.Local.Slot] = true
		}
	}
	return &value, nil
}

func (s *stateStore) save(value *state) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if len(data) > maximumStateBytes {
		return errors.New("state file exceeded size limit")
	}
	name := "state-" + uuid.NewString() + ".tmp"
	file, err := s.root.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer s.root.Remove(name)
	_, writeErr := file.Write(data)
	if err := errors.Join(writeErr, file.Sync(), file.Close()); err != nil {
		return err
	}
	if err := s.root.Rename(name, "state.json"); err != nil {
		return err
	}
	dir, err := s.root.Open(".")
	if err != nil {
		return err
	}
	defer dir.Close()
	if s.syncDir != nil {
		return s.syncDir(dir)
	}
	return dir.Sync()
}

func (l *lease) validateLocal(device string) error {
	if l.Local == nil {
		return nil
	}
	a := l.Local
	if (a.JobCompleted && !a.JobStarted) || ((a.JobStarted || a.JobCompleted || a.Fenced || a.FenceIntent) && a.Phase != localIssued) || (a.FenceIntent && a.Fenced) {
		return errors.New("invalid local job state")
	}
	if device == "" || a.DeviceID != device || a.Slot < 0 || a.Slot >= maximumAssignments || a.Expires.IsZero() || l.DispatchIntent || a.WorkflowRunID < 0 {
		return errors.New("invalid local lease identity")
	}
	switch a.Phase {
	case localOffered, localDeclined, localAccepted:
		if l.RunnerID != 0 {
			return errors.New("unissued local lease has credentials")
		}
	case localIssued:
		if l.RunnerID == 0 {
			return errors.New("invalid issued local lease")
		}
	default:
		return errors.New("invalid local lease phase")
	}
	return nil
}
