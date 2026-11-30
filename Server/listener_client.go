package main

import (
	"context"

	"github.com/actions/scaleset"
	"github.com/actions/scaleset/listener"
)

// The upstream listener deliberately strips cancellation while acknowledging
// messages and acquiring jobs. Bind those calls back to their worker's lifetime.
type shutdownAwareListenerClient struct {
	listener.Client
	lifetime context.Context
	loop     *coordinatorLoop
	pending  *scaleset.RunnerScaleSetMessage
}

func (c *shutdownAwareListenerClient) requestContext(ctx context.Context) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(c.lifetime, cancel)
	if c.lifetime.Err() != nil {
		cancel()
	}
	return ctx, func() { stop(); cancel() }
}

// The SDK reads and acknowledges one message at a time on the listener goroutine.
func (c *shutdownAwareListenerClient) GetMessage(ctx context.Context, lastID, capacity int) (*scaleset.RunnerScaleSetMessage, error) {
	msg, err := c.Client.GetMessage(ctx, lastID, capacity)
	c.pending = nil
	if err == nil && msg != nil && (len(msg.JobStartedMessages) != 0 || len(msg.JobCompletedMessages) != 0) {
		c.pending = msg
	}
	return msg, err
}

func (c *shutdownAwareListenerClient) DeleteMessage(ctx context.Context, id int) error {
	ctx, cancel := c.requestContext(ctx)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return err
	}
	if msg := c.pending; msg != nil && msg.MessageID == id {
		err := c.loop.enqueue(c.loop.jobEvents, coordinatorCall{ctx: ctx, run: func(ctx context.Context) error {
			worker := c.loop.worker
			for _, job := range msg.JobStartedMessages {
				if err := worker.assigned(job.RunnerName).recordLocalJob(job.RunnerID, job.WorkflowRunID, jobStarted); err != nil {
					return err
				}
			}
			for _, job := range msg.JobCompletedMessages {
				if err := worker.recordCompletion(job); err != nil {
					return err
				}
			}
			return nil
		}})
		if err != nil {
			return err
		}
	}
	if err := c.lifetime.Err(); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return c.Client.DeleteMessage(ctx, id)
}

func (c *shutdownAwareListenerClient) AcquireJobs(ctx context.Context, ids []int64) ([]int64, error) {
	ctx, cancel := c.requestContext(ctx)
	defer cancel()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return c.Client.AcquireJobs(ctx, ids)
}
