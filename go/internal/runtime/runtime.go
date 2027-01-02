// Package runtime ports core/runtime: the driver of the loop.
//
// It does three things only:
//  1. receive actions, call Reduce(state, action, now);
//  2. flatten the returned Cmds: Redispatch reduces again immediately,
//     RunAgent / RunTools / RunCompact enter the deferred effect queue;
//  3. await at effect boundaries — nowhere else does the loop wait.
//
// There is no "agent loop" here: no `while (still working)`, no recursive
// agent call. The loop is actions in, actions out, wired to itself — the
// driver is just the conveyor belt.
//
// Go shape (plan §3.1 phase 2): every reduction happens under the agent's
// single lock, in one total order — the Go equivalent of MoonBit's
// run-to-completion pump. Dispatch.Send is a rendezvous: the caller (an
// effect goroutine) blocks until its action has been reduced, mirroring
// MoonBit's "dispatch.send() reduces on the spot" — replay-style tests that
// read state right after a stream callback port unchanged. Effects run on
// their own goroutines against a snapshot taken at launch; they never hold
// the live AgentState. Cancellation rides a context.Context into every
// effect; AbortRequest's reduction mirrors state.aborted into an atomic
// flag that ProviderHooks.should_abort polls (the reducer itself stays a
// pure function). Time is injected (the clock); the reducer reads no clock
// and no environment.
//
// MoonBit spec: core/runtime/runtime.mbt (frozen baseline).
package runtime

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/loop"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
)

// ErrBudgetExhausted is raised once the anti-livelock budget hits zero.
// The loop dies on the spot, state stops advancing, and every later
// reduction fails with the same error — the budget is never refilled
// (obs-4 verified). Caller contract: the CLI's send catches it (error exit,
// main's runtime_failure); the web pump task has no catch — budget
// exhaustion ends the pump task with the error and the service stops
// taking input. Consumption: one unit per reduced action (every streamed
// delta / tool event / persist receipt), so 100k actions per run; only
// extra-long sessions (tens of thousands of streamed deltas) need to care.
var ErrBudgetExhausted = errors.New("budget exhausted: the loop stopped consuming actions")

const defaultBudget = 100000

// Dispatch is the handle an effect uses to send results back to the loop
// (token deltas, tool results, errors). It is SYNCHRONOUS: the action is
// reduced before Send returns, and effects produced along the way enter the
// deferred queue — so a stream callback can send many entries in a row
// without blowing the stack or scrambling the current effect's ordering.
type Dispatch struct {
	agent *Agent
}

// Send hands one action to the loop and waits for its reduction.
func (d *Dispatch) Send(a action.AgentAction) error {
	return d.agent.pump(a)
}

// EffectFunc is one effect implementation. It receives the state SNAPSHOT
// taken at launch (never the live state) and the dispatch handle. To change
// state it can only send actions.
type EffectFunc func(ctx context.Context, snap state.AgentState, d *Dispatch) error

// ToolsEffectFunc is the RunTools shape: it also carries the batch.
type ToolsEffectFunc func(ctx context.Context, snap state.AgentState, calls []message.ToolCall, d *Dispatch) error

// EffectTable holds the real implementations of RunAgent / RunTools /
// RunCompact. Each entry gets "the state at that moment" plus dispatch — it
// cannot see the store, cannot mutate state.
type EffectTable struct {
	RunAgent   EffectFunc
	RunTools   ToolsEffectFunc
	RunCompact EffectFunc
}

// EventSink receives every reduced action at an async boundary.
//
// Why not deliver during reduction: reduction is a synchronous pure function
// (stream callbacks reduce through it too), while the event's target (e.g.
// an extension host's line protocol) writes processes and waits for
// receipts. Events queue here; actual delivery happens at the next effect
// boundary in Run — in action order.
//
// Typical use: extension turn_start / turn_end hooks (tool_execution_* does
// not go through here — the tool-execution side emits those directly, so
// they can block before/after the tool really runs).
//
// Delivery failures do not touch the loop — hooks are observers, not a link
// in the chain.
type EventSink func(a action.AgentAction)

// Observer sees every reduced action together with the post-action state.
// This is the render layer's only entry: streaming deltas reach it one by
// one (while the effect is still running), so terminal and web both draw
// incrementally. The callback must not call back into the Agent (it runs
// under the agent's lock).
type Observer func(a action.AgentAction, s state.AgentState)

// Agent is one assembled loop.
type Agent struct {
	mu        sync.Mutex
	stateVal  state.AgentState
	table     EffectTable
	clock     func() int64
	ctx       context.Context
	queue     []action.AgentAction
	head      int
	deferred  []loop.Cmd
	budget    int
	inFlight  int
	processed int
	observer  Observer
	sink      EventSink
	events    []action.AgentAction
	aborted   atomic.Bool
	runMu     sync.Mutex
}

// NewAgent assembles the loop. clock is injected: the reducer is clock-free
// (a pure function); the driver stamps the time exactly once per action.
func NewAgent(s state.AgentState, table EffectTable, clock func() int64) *Agent {
	if clock == nil {
		clock = defaultClock
	}
	return &Agent{
		stateVal: s,
		table:    table,
		clock:    clock,
		ctx:      context.Background(),
		budget:   defaultBudget,
	}
}

// UseContext replaces the context handed to every effect (cancellation
// source). Call before starting turns.
func (a *Agent) UseContext(ctx context.Context) {
	a.mu.Lock()
	a.ctx = ctx
	a.mu.Unlock()
}

// Context is the effect-side cancellation source.
func (a *Agent) Context() context.Context {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.ctx
}

// Aborted mirrors state.aborted for ProviderHooks.should_abort polling; the
// reducer stays pure, the driver does the mirroring.
func (a *Agent) Aborted() bool { return a.aborted.Load() }

func defaultClock() int64 { return time.Now().UnixMilli() }

// Observe subscribes "on every reduced action".
func (a *Agent) Observe(f Observer) {
	a.mu.Lock()
	a.observer = f
	a.mu.Unlock()
}

// DeliverActions subscribes the async event sink: the same trigger points as
// Observe, but delivery waits for the next effect boundary (delivered one by
// one in flushDeferred). Both can coexist: rendering goes synchronous (not
// one frame lost), extensions go async (they wait on processes).
func (a *Agent) DeliverActions(sink EventSink) {
	a.mu.Lock()
	a.sink = sink
	a.mu.Unlock()
}

// drainEvents delivers queued events. Delivery runs OUTSIDE the agent lock:
// sinks must be able to call back into the agent (Enqueue — the extension
// injection path: a hook that queues a followUp as its turn_start arrives).
// Under the lock we only swap the pending events out; order is preserved.
// Delivery failures do not touch the loop — hooks are observers, not a link
// in the chain — so a panicking hook is contained here (MoonBit catches per
// delivery).
func (a *Agent) drainEvents() {
	a.mu.Lock()
	if len(a.events) == 0 || a.sink == nil {
		a.events = nil
		a.mu.Unlock()
		return
	}
	pending := a.events
	a.events = nil
	sink := a.sink
	a.mu.Unlock()
	for _, act := range pending {
		func() {
			defer func() { _ = recover() }()
			sink(act)
		}()
	}
}

// DispatchUI reduces one action SYNCHRONOUSLY: no queueing, no deferred
// queue, no anti-livelock budget consumed.
//
// Only feed it Ui actions: their wiring emits no Cmds, so the reduction
// cannot spin up any effect. Key loops can call it safely mid-generation —
// the observer fires as usual and the next frame carries the new UI state.
// The call runs under the agent lock, so it serializes with any running
// effect's reductions.
func (a *Agent) DispatchUI(act action.AgentAction) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := a.clock()
	next, cmds := loop.Reduce(a.stateVal, act, now)
	a.stateVal = next
	a.processed++
	if a.observer != nil {
		a.observer(act, next)
	}
	a.aborted.Store(next.Aborted)
	if a.sink != nil {
		a.events = append(a.events, act)
	}
	return a.absorbLocked(cmds)
}

// Enqueue puts one action into the queue without executing it.
func (a *Agent) Enqueue(act action.AgentAction) {
	a.mu.Lock()
	a.queue = append(a.queue, act)
	a.mu.Unlock()
}

// Send takes one action and immediately runs the loop until no pending
// action remains.
func (a *Agent) Send(act action.AgentAction) error {
	a.Enqueue(act)
	return a.Run()
}

// Run drives the loop until the external queue is empty and all deferred
// effects have executed.
//
// Concurrent entry is serialized on runMu (review F3, phase-5 prep): a
// second goroutine calling Send/Run while a turn is in flight waits for the
// running driver to finish, instead of interleaving queue-head order and
// running two effects against one state. MoonBit is single-tasked and names
// this trap in effect.mbt; the Go contract is "one driver at a time, others
// queue". DispatchUI / ReduceInline stay outside it (their semantics are
// reduce-only).
func (a *Agent) Run() error {
	a.runMu.Lock()
	defer a.runMu.Unlock()
	for {
		a.drainEvents()
		a.mu.Lock()
		if a.head < len(a.queue) {
			act := a.queue[a.head]
			a.head++
			if a.head == len(a.queue) {
				// Queue drained: shrink the array so long sessions don't
				// grow without bound.
				a.queue = a.queue[:0]
				a.head = 0
			}
			a.mu.Unlock()
			if err := a.pump(act); err != nil {
				return err
			}
			continue
		}
		if len(a.deferred) > 0 {
			a.mu.Unlock()
			if err := a.flushDeferred(); err != nil {
				return err
			}
			continue
		}
		a.mu.Unlock()
		return nil
	}
}

// pump reduces one action synchronously: state transition + wiring + routing
// the Cmds to "reduce again now" or the deferred queue.
//
// It is synchronous, so effects can call it from stream callbacks at any
// moment; only RunAgent / RunTools actually wait, and they wait in
// flushDeferred.
func (a *Agent) pump(act action.AgentAction) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.pumpLocked(act)
}

func (a *Agent) pumpLocked(act action.AgentAction) error {
	if a.budget <= 0 {
		return ErrBudgetExhausted
	}
	a.budget--
	now := a.clock()
	next, cmds := loop.Reduce(a.stateVal, act, now)
	a.stateVal = next
	a.processed++
	if a.observer != nil {
		a.observer(act, next)
	}
	a.aborted.Store(next.Aborted)
	if a.sink != nil {
		a.events = append(a.events, act)
	}
	return a.absorbLocked(cmds)
}

// absorbLocked routes a batch of Cmds: Redispatch reduces immediately (one
// loop step), effects enter the deferred queue.
func (a *Agent) absorbLocked(cmds []loop.Cmd) error {
	for _, cmd := range loop.FlattenCmds(cmds) {
		switch cmd.Kind {
		case loop.CmdRedispatch:
			if err := a.pumpLocked(cmd.Action); err != nil {
				return err
			}
		case loop.CmdNoop, loop.CmdBatch:
			// Flattened already; nothing to do.
		default:
			a.deferred = append(a.deferred, cmd)
		}
	}
	return nil
}

// flushDeferred awaits every queued effect in order.
//
// Effects can produce new deferred entries while running (e.g. llm.done with
// tools → RunTools), so this loops until the queue empties — but each round
// awaits exactly one effect; effects never nest.
func (a *Agent) flushDeferred() error {
	for {
		// Deliver events BEFORE the next effect: hooks see the order of
		// actions, and turn_start arrives before its turn's LLM call.
		a.drainEvents()
		a.mu.Lock()
		if len(a.deferred) == 0 {
			a.mu.Unlock()
			return nil
		}
		cmd := a.deferred[0]
		a.deferred = a.deferred[1:]
		switch cmd.Kind {
		case loop.CmdRedispatch:
			// Recover-wrapped (review F9): an observer panic inside
			// pumpLocked must not skip the unlock and wedge every later
			// caller. pump/DispatchUI/ReduceInline already hold the lock via
			// defer; this inline branch is the only manual one.
			err := func() (err error) {
				defer func() {
					if r := recover(); r != nil {
						err = fmt.Errorf("loop observer panicked: %v", r)
					}
				}()
				return a.pumpLocked(cmd.Action)
			}()
			a.mu.Unlock()
			if err != nil {
				return err
			}
			continue
		case loop.CmdNoop, loop.CmdBatch:
			a.mu.Unlock()
			continue
		}
		// Effect commands. The in-flight counter wraps the whole await:
		// while an effect runs, busy() is true — the session-switch drain
		// loop relies on it to wait for the turn to actually land (R6-M1).
		a.inFlight++
		snap := a.stateVal.Clone()
		d := &Dispatch{agent: a}
		ctx := a.ctx
		fn, calls := a.effectForLocked(cmd)
		a.mu.Unlock()
		errCh := make(chan error, 1)
		go func() {
			errCh <- fn(ctx, snap, calls, d)
		}()
		err := <-errCh
		a.mu.Lock()
		a.inFlight--
		a.mu.Unlock()
		if err != nil {
			return err
		}
	}
}

func (a *Agent) effectForLocked(cmd loop.Cmd) (func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error, []message.ToolCall) {
	switch cmd.Kind {
	case loop.CmdRunAgent:
		run := a.table.RunAgent
		return func(ctx context.Context, s state.AgentState, _ []message.ToolCall, d *Dispatch) error {
			if run == nil {
				return nil
			}
			return run(ctx, s, d)
		}, nil
	case loop.CmdRunTools:
		run := a.table.RunTools
		calls := cmd.Calls
		return func(ctx context.Context, s state.AgentState, _ []message.ToolCall, d *Dispatch) error {
			if run == nil {
				return nil
			}
			return run(ctx, s, calls, d)
		}, cmd.Calls
	case loop.CmdRunCompact:
		run := a.table.RunCompact
		return func(ctx context.Context, s state.AgentState, _ []message.ToolCall, d *Dispatch) error {
			if run == nil {
				return nil
			}
			return run(ctx, s, d)
		}, nil
	}
	return func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error {
		return nil
	}, nil
}

// PumpPending runs another round from the current state (for external
// effects that only enqueue without having finished).
func (a *Agent) PumpPending() error { return a.Run() }

// Pending: does the loop still have actions to process?
func (a *Agent) Pending() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.head < len(a.queue) || len(a.deferred) > 0
}

// Queued: actions enqueued but not yet reduced (running effects not
// included).
//
// For callers like session switching that "finish reducing what we already
// accepted, then switch": it waits for reductions only, not effects
// (pending()'s deferred would wait for the whole turn).
func (a *Agent) Queued() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return len(a.queue) - a.head
}

// Busy: is an effect being awaited (LLM streaming / tool execution /
// compaction)?
//
// pending() is always false while an effect runs (its entry was already
// removed from deferred), so "is a turn still running" must be
// `pending() || busy()` (R6-M1).
func (a *Agent) Busy() bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.inFlight > 0
}

// ReduceInline synchronously reduces one PURE-STATE action: it does not go
// through Run's event loop — nothing else in the queue is touched and no
// deferred effect is spun up.
//
// For persist receipts (SessionPersisted) and other pure state updates:
// safe to call from any context — finishing via Send() would run the whole
// loop in the caller's context, and with an unreduced user input sitting in
// the queue it would drag the entire LLM turn along with it.
func (a *Agent) ReduceInline(act action.AgentAction) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.budget <= 0 {
		return ErrBudgetExhausted
	}
	a.budget--
	now := a.clock()
	next, cmds := loop.Reduce(a.stateVal, act, now)
	a.stateVal = next
	a.processed++
	if a.observer != nil {
		a.observer(act, next)
	}
	a.aborted.Store(next.Aborted)
	if a.sink != nil {
		a.events = append(a.events, act)
	}
	return a.absorbLocked(cmds)
}

// State returns a snapshot of the current state (safe to keep and read).
func (a *Agent) State() state.AgentState {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.stateVal.Clone()
}

// Processed: how many actions have been reduced (tests and demos).
func (a *Agent) Processed() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.processed
}

// BudgetLeft: remaining anti-livelock budget (tests).
func (a *Agent) BudgetLeft() int {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.budget
}

// setBudget overrides the budget (tests; obs-4).
func (a *Agent) setBudget(b int) {
	a.mu.Lock()
	a.budget = b
	a.mu.Unlock()
}
