// Composition checking: kernel decisions vs host behavior, consistent.
// Ported from core/runtime/composition_wbtest.mbt (frozen baseline).
//
// The scenario layer (internal/loop) verifies the pure reducer; the
// enumeration layer (modelcheck_test.go) verifies the reachable state space;
// this layer verifies the third: THE WHOLE LOOP ON A REAL HOST EFFECT TABLE —
// when the host misbehaves in every way (missing results, wrong ids, user
// interrupt delivered early or late), the kernel's guarantees still hold.
// In vHarness terms this is the test double of "composition proof of kernel ×
// async host".
package runtime

import (
	"context"
	"strings"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/loop"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
)

// The composition observer: verify the invariants at EVERY step of the
// running loop — alternating kernel decisions and host behavior must never
// break the properties.
func compositionWatch(agent *Agent, failures *[]string) {
	agent.Observe(func(a action.AgentAction, s state.AgentState) {
		if violations := loop.AsyncSafetyViolations(s); len(violations) > 0 {
			*failures = append(*failures, a.Name()+" 之后："+strings.Join(violations, "; "))
		}
	})
}

// The host effect table: the FIRST thing in the batch is delivering the user
// interrupt (earlier than the host filling results), then it runs the tools
// normally, returns results, reports the batch done — the worst case of "a
// well-behaved host without a should_abort hook".
func abortDeliveryTable(runAgentCalls *int) EffectTable {
	return EffectTable{
		RunAgent: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			*runAgentCalls++
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content: []message.Content{
						message.TextContent("先查"),
						message.ToolCallContent(message.ToolCall{ID: "c1", Name: "read", Arguments: "{}"}),
					},
					StopReason: "toolUse",
				},
			}})
		},
		RunTools: func(_ context.Context, _ state.AgentState, calls []message.ToolCall, d *Dispatch) error {
			// The user interrupt enters the kernel BEFORE the host fills
			// results (simulated delivery ordering).
			if err := d.Send(action.AbortRequestAction{}); err != nil {
				return err
			}
			for _, call := range calls {
				if err := d.Send(action.ToolStartAction{Call: call}); err != nil {
					return err
				}
				if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
					ToolCallID: call.ID, ToolName: call.Name,
					Content: []message.Content{message.TextContent("照样跑完了")},
				}}); err != nil {
					return err
				}
			}
			return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
		},
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

// Composition: the interrupt runs through the batch, the host has no hooks —
// no second LLM call starts, and every result pairs.
func TestAbortThroughBatchHostWithoutHooks(t *testing.T) {
	runAgentCalls := 0
	agent := seedAgent(t, abortDeliveryTable(&runAgentCalls))
	var failures []string
	compositionWatch(agent, &failures)
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查一下"}})
	// After the interrupt the turn must close: no second LLM call (the host
	// cannot burn more money).
	if runAgentCalls != 1 {
		t.Fatalf("run agent calls = %d", runAgentCalls)
	}
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopAborted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	// Every call's result is there (host-filled or kernel-synthesized); the
	// sequence is legal.
	if len(failures) != 0 {
		t.Fatalf("failures = %v", failures)
	}
}

// The host misses results: reports ToolStart / ToolBatchDone only, not one
// ToolResult. The kernel must synthesize failure results for the orphans at
// batch close — the message sequence must stay legal.
func resultLessTable() EffectTable {
	return EffectTable{
		RunAgent: func(_ context.Context, snap state.AgentState, d *Dispatch) error {
			lastRole := ""
			if n := len(snap.Messages); n > 0 {
				lastRole = snap.Messages[n-1].Role()
			}
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			if lastRole == "toolResult" {
				return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
					Message: message.AssistantPart{
						Content:    []message.Content{message.TextContent("查完了。")},
						StopReason: "stop",
					},
				}})
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content: []message.Content{
						message.TextContent("先查"),
						message.ToolCallContent(message.ToolCall{ID: "c1", Name: "bash", Arguments: "{}"}),
					},
					StopReason: "toolUse",
				},
			}})
		},
		RunTools: func(_ context.Context, _ state.AgentState, calls []message.ToolCall, d *Dispatch) error {
			for _, call := range calls {
				if err := d.Send(action.ToolStartAction{Call: call}); err != nil {
					return err
				}
			}
			// No results; straight to batch done (the closest stand-in for a
			// crashed host).
			return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
		},
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

func TestHostMissesResultsKernelSynthesizes(t *testing.T) {
	agent := seedAgent(t, resultLessTable())
	var failures []string
	compositionWatch(agent, &failures)
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查一下"}})
	// The kernel-synthesized failure result must appear at batch close.
	synthesized := false
	s := agent.State()
	for _, m := range s.Messages {
		if m.Kind == message.KindToolResult && m.Result.ToolCallID == "c1" &&
			m.Result.IsError && strings.Contains(message.ContentsText(m.Result.Content), "中断") {
			synthesized = true
		}
	}
	if !synthesized {
		t.Fatal("the synthesized failure result is missing")
	}
	if len(failures) != 0 {
		t.Fatalf("failures = %v", failures)
	}
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
}

// The host sends a WRONG id: reports a result that isn't in the batch. The
// kernel must reject it (better lost than wrong), then synthesize orphan
// results for the real calls at batch close.
func wrongIdTable() EffectTable {
	return EffectTable{
		RunAgent: func(_ context.Context, snap state.AgentState, d *Dispatch) error {
			lastRole := ""
			if n := len(snap.Messages); n > 0 {
				lastRole = snap.Messages[n-1].Role()
			}
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			if lastRole == "toolResult" {
				return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
					Message: message.AssistantPart{
						Content:    []message.Content{message.TextContent("查完了。")},
						StopReason: "stop",
					},
				}})
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content: []message.Content{
						message.TextContent("先查"),
						message.ToolCallContent(message.ToolCall{ID: "c1", Name: "read", Arguments: "{}"}),
					},
					StopReason: "toolUse",
				},
			}})
		},
		RunTools: func(_ context.Context, _ state.AgentState, calls []message.ToolCall, d *Dispatch) error {
			for _, call := range calls {
				if err := d.Send(action.ToolStartAction{Call: call}); err != nil {
					return err
				}
			}
			if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
				ToolCallID: "zz", ToolName: "read",
				Content: []message.Content{message.TextContent("发错的结果")},
			}}); err != nil {
				return err
			}
			return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
		},
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

func TestHostWrongIdRejected(t *testing.T) {
	agent := seedAgent(t, wrongIdTable())
	var failures []string
	compositionWatch(agent, &failures)
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查一下"}})
	// zz's result must not enter messages.
	s := agent.State()
	for _, m := range s.Messages {
		if m.Kind == message.KindToolResult && m.Result.ToolCallID == "zz" {
			t.Fatal("the wrong-id result must be rejected")
		}
	}
	// c1's result must exist (kernel-synthesized failure result).
	c1Resolved := false
	for _, m := range s.Messages {
		if m.Kind == message.KindToolResult && m.Result.ToolCallID == "c1" {
			c1Resolved = true
		}
	}
	if !c1Resolved {
		t.Fatal("c1's orphan result is missing")
	}
	if len(failures) != 0 {
		t.Fatalf("failures = %v", failures)
	}
}

// Composition + queues: when the interrupted turn closes, the queued followUp
// is not auto-delivered (cancelling must not release the actions queued
// behind it) — the whole-loop version.
func TestCompositionInterruptWithholdsQueuedFollowUp(t *testing.T) {
	calls := 0
	agent := seedAgent(t, abortDeliveryTable(&calls))
	var failures []string
	compositionWatch(agent, &failures)
	// The extension injection point: queue the followUp at turn_start
	// delivery (the effect boundary) — the same path a real extension takes
	// when it cuts in at turn start.
	agent.DeliverActions(func(a action.AgentAction) {
		if _, ok := a.(action.TurnStartAction); ok {
			agent.Enqueue(action.QueueInputAction{Input: action.QueuedInputAction{
				Text: "答完接着说", Kind: common.FollowUp,
			}})
		}
	})
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查一下"}})
	// Interrupted close: the followUp stays queued, no automatic new turn.
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopAborted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	if len(s.FollowUpQueue) != 1 {
		t.Fatalf("follow-up queue = %d", len(s.FollowUpQueue))
	}
	if len(failures) != 0 {
		t.Fatalf("failures = %v", failures)
	}
}
