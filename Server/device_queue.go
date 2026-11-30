package main

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"sync"
	"time"
)

type deviceSlot struct {
	availableUntil time.Time
	owner          string
	releasedOwner  string
	runner         string
	offer          *deviceOffer
	lease          localLease
	polling        bool
	recheck        bool
	changed        chan struct{}
}

func (s *deviceSlot) idle(now time.Time) bool {
	return s.owner == "" && now.Before(s.availableUntil)
}

// Capacity is advertised by idle Mac workers, not inferred from repository demand.
type deviceQueue struct {
	mu        sync.Mutex
	slots     [maximumAssignments]deviceSlot
	waiting   []string
	verifying map[string]bool
	wake      map[string]chan struct{}
}

func newDeviceQueue(wake map[string]chan struct{}) *deviceQueue {
	q := &deviceQueue{wake: wake, verifying: make(map[string]bool)}
	for i := range q.slots {
		q.slots[i].changed = make(chan struct{}, 1)
	}
	return q
}

func (q *deviceQueue) wait(owner string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if !slices.Contains(q.waiting, owner) {
		q.waiting = append(q.waiting, owner)
	}
	q.wakeNext()
}

func (q *deviceQueue) canClaim(owner string) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.claimableSlot(owner) >= 0
}

// Each waiting queue has first choice of one returning slot. A slow first
// queue keeps its place without withholding additional idle slots.
func (q *deviceQueue) claimableSlot(owner string) int {
	ahead := 0
	for _, waiter := range q.waiting {
		if waiter == owner {
			break
		}
		if !q.verifying[waiter] {
			ahead++
		}
	}
	now := time.Now()
	for i := range q.slots {
		if q.slots[i].idle(now) {
			if ahead == 0 {
				return i
			}
			ahead--
		}
	}
	return -1
}

func (q *deviceQueue) claim(owner, runner string) (int, bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	i := q.claimableSlot(owner)
	if i < 0 {
		return 0, false
	}
	q.waiting = slices.DeleteFunc(q.waiting, func(value string) bool { return value == owner })
	slot := &q.slots[i]
	slot.owner, slot.runner, slot.availableUntil = owner, runner, time.Time{}
	q.wakeNext()
	return i, true
}

func (q *deviceQueue) forget(owner string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.waiting = slices.DeleteFunc(q.waiting, func(value string) bool { return value == owner })
	q.wakeNext()
}

func (q *deviceQueue) setVerifying(owner string, active bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if q.verifying[owner] == active {
		return
	}
	if active {
		q.verifying[owner] = true
	} else {
		delete(q.verifying, owner)
	}
	q.wakeNext()
}

func (q *deviceQueue) redrive(owner string) {
	select {
	case q.wake[owner] <- struct{}{}:
	default:
	}
}

func (q *deviceQueue) wakeNext() {
	if len(q.waiting) == 0 {
		return
	}
	idle := 0
	now := time.Now()
	for i := range q.slots {
		if q.slots[i].idle(now) {
			idle++
		}
	}
	for _, owner := range q.waiting {
		if idle == 0 {
			break
		}
		if !q.verifying[owner] {
			q.redrive(owner)
			idle--
		}
	}
}

func (q *deviceQueue) rebind(s *state) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	for _, l := range s.Leases {
		if l.Local == nil {
			continue
		}
		slot := &q.slots[l.Local.Slot]
		if slot.owner != "" && slot.owner != s.Owner {
			return errors.New("multiple local assignments occupy one Mac slot; recover their original coordinators before combining repositories")
		}
	}
	for i := range q.slots {
		slot := &q.slots[i]
		l := s.Leases[slot.runner]
		if slot.owner == s.Owner && (l == nil || l.Local == nil || l.Local.Slot != i) {
			q.release(slot)
		}
	}
	for _, l := range s.Leases {
		if l.Local == nil {
			continue
		}
		slot := &q.slots[l.Local.Slot]
		slot.owner, slot.runner = s.Owner, l.Name
		slot.availableUntil = time.Time{}
	}
	q.publish(s)
	return nil
}

func (q *deviceQueue) clearAvailability(index int) {
	q.mu.Lock()
	defer q.mu.Unlock()
	slot := &q.slots[index]
	if slot.owner == "" {
		slot.availableUntil = time.Time{}
	}
}

func (q *deviceQueue) expireAllAvailability() {
	q.mu.Lock()
	defer q.mu.Unlock()
	for i := range q.slots {
		slot := &q.slots[i]
		if slot.owner == "" {
			slot.availableUntil = time.Time{}
			if slot.polling {
				// Wake any live long-poll with 204 so a healthy sibling slot immediately
				// re-polls and re-advertises itself, while a dead/sleeping Mac stays quiet.
				slot.recheck = true
				select {
				case slot.changed <- struct{}{}:
				default:
				}
			}
		}
	}
}

func (q *deviceQueue) setPolling(index int, active bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	slot := &q.slots[index]
	slot.polling = active
	if !active {
		slot.recheck = false
	}
}

func (q *deviceQueue) consumeRecheck(index int) bool {
	q.mu.Lock()
	defer q.mu.Unlock()
	slot := &q.slots[index]
	if !slot.recheck {
		return false
	}
	slot.recheck = false
	return true
}

func (q *deviceQueue) update(s *state) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.publish(s)
}

func (q *deviceQueue) publish(s *state) {
	for i := range q.slots {
		slot := &q.slots[i]
		if slot.owner != s.Owner {
			continue
		}
		previousOffer, previousLease := slot.offer, slot.lease
		l := s.Leases[slot.runner]
		if l == nil || l.Local == nil {
			q.release(slot)
			continue
		}
		slot.offer, slot.lease = nil, localLease{}
		if !l.CleanupIntent && l.Local.Phase == localOffered {
			slot.offer = &deviceOffer{Slot: i, Owner: s.Owner, Runner: l.Name, Repository: s.Config.Repository, Platform: s.Config.platform(), Architecture: "arm64"}
			slot.lease = *l.Local
		}
		if (previousOffer == nil) != (slot.offer == nil) || (previousOffer != nil && slot.offer != nil && (*previousOffer != *slot.offer || previousLease != slot.lease)) {
			select {
			case slot.changed <- struct{}{}:
			default:
			}
		}
	}
}

// Caller holds q.mu. An outstanding long poll can advertise the released slot immediately.
func (q *deviceQueue) release(slot *deviceSlot) {
	slot.releasedOwner = slot.owner
	slot.owner, slot.runner, slot.availableUntil = "", "", time.Time{}
	slot.offer, slot.lease = nil, localLease{}
	if slot.polling {
		slot.availableUntil = time.Now().Add(availabilityLifetime)
		q.wakeNext()
		q.redrive(slot.releasedOwner)
		slot.releasedOwner = ""
	}
	select {
	case slot.changed <- struct{}{}:
	default:
	}
}

func (q *deviceQueue) pollNow(index int) *deviceOffer {
	q.mu.Lock()
	defer q.mu.Unlock()
	slot := &q.slots[index]
	if slot.recheck {
		return nil
	}
	if slot.owner == "" {
		slot.availableUntil = time.Now().Add(availabilityLifetime)
		q.wakeNext()
		// Refresh completed demand only once the Mac advertises new capacity.
		q.redrive(slot.releasedOwner)
		slot.releasedOwner = ""
	}
	if slot.offer == nil || slot.lease.expired() {
		return nil
	}
	offer := *slot.offer
	return &offer
}

type deviceRouter struct {
	device string
	queue  *deviceQueue
	mu     sync.RWMutex
	loops  map[string]*coordinatorLoop
}

func newDeviceRouter(device string, loops []*coordinatorLoop) (*deviceRouter, error) {
	d := &deviceRouter{device: device, loops: make(map[string]*coordinatorLoop)}
	wake := make(map[string]chan struct{}, len(loops))
	for _, loop := range loops {
		owner := loop.worker.state.Owner
		if _, exists := d.loops[owner]; exists {
			return nil, errors.New("duplicate coordinator queue identity")
		}
		d.loops[owner] = loop
		wake[owner] = loop.capacityChanged
	}
	d.queue = newDeviceQueue(wake)
	for _, loop := range loops {
		if err := d.queue.rebind(loop.worker.state); err != nil {
			return nil, err
		}
		loop.worker.device = d.queue
	}
	return d, nil
}

func (q *deviceQueue) suspend(owner string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	for i := range q.slots {
		slot := &q.slots[i]
		if slot.owner != owner || slot.offer == nil {
			continue
		}
		slot.offer, slot.lease = nil, localLease{}
		select {
		case slot.changed <- struct{}{}:
		default:
		}
	}
}

func (d *deviceRouter) suspend(owner string) {
	d.mu.Lock()
	d.loops[owner] = nil
	d.mu.Unlock()
	d.queue.suspend(owner)
}

func (d *deviceRouter) rebind(loop *coordinatorLoop) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.queue.rebind(loop.worker.state); err != nil {
		return err
	}
	owner := loop.worker.state.Owner
	loop.worker.device = d.queue
	loop.capacityChanged = d.queue.wake[owner]
	d.loops[owner] = loop
	return nil
}

func (d *deviceRouter) poll(ctx context.Context, request deviceRequest) (*deviceOffer, error) {
	if request.DeviceID == "" || request.DeviceID != d.device {
		return nil, &deviceError{status: http.StatusForbidden, message: "device identity does not match"}
	}
	d.queue.setPolling(request.Slot, true)
	defer d.queue.setPolling(request.Slot, false)
	timer := time.NewTimer(20 * time.Second)
	defer timer.Stop()
	for {
		if err := ctx.Err(); err != nil {
			d.queue.clearAvailability(request.Slot)
			return nil, err
		}
		if offer := d.queue.pollNow(request.Slot); offer != nil {
			return offer, nil
		}
		select {
		case <-ctx.Done():
			d.queue.clearAvailability(request.Slot)
			return nil, ctx.Err()
		case <-timer.C:
			return nil, nil
		case <-d.queue.slots[request.Slot].changed:
			if d.queue.consumeRecheck(request.Slot) {
				return nil, nil
			}
		}
	}
}

func (d *deviceRouter) invoke(ctx context.Context, request deviceRequest, run func(context.Context, *coordinator) error) error {
	return d.invokeCall(ctx, request, false, run)
}

func (d *deviceRouter) invokeRenewal(ctx context.Context, request deviceRequest, run func(context.Context, *coordinator) error) error {
	return d.invokeCall(ctx, request, true, run)
}

func (d *deviceRouter) invokeCall(ctx context.Context, request deviceRequest, renewal bool, run func(context.Context, *coordinator) error) error {
	d.mu.RLock()
	loop, known := d.loops[request.Owner]
	d.mu.RUnlock()
	if !known {
		return &deviceError{status: http.StatusConflict, message: "coordinator queue identity does not match; retain local recovery state"}
	}
	if loop == nil {
		return &deviceError{status: http.StatusServiceUnavailable, message: "coordinator is stopping; retry with the same recovery state"}
	}
	invoke := loop.invoke
	if renewal {
		invoke = loop.invokeRenewal
	}
	err := invoke(ctx, func(ctx context.Context) error { return run(ctx, loop.worker) })
	var rejection *deviceError
	if err != nil && !onlyCancellation(err) && !errors.As(err, &rejection) {
		loop.worker.logger.Error("Device request failed", "error", err)
	}
	return err
}
