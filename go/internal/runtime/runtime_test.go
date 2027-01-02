// Whole-loop tests: fake effect tables attached, one user message runs to
// idle. Ported from core/runtime/runtime_wbtest.mbt (frozen baseline).
//
// These watch "the loop spins by itself" — the reducer has no while, and no
// effect calls the next effect; they only send actions, and the runtime wires
// the loop together.
package runtime

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

func runtimeTestState() state.AgentState {
	return state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt:   "你是助手",
		ProviderName:   "fake",
		ModelID:        "fake-1",
		ThinkingLevel:  "off",
		ToolNames:      []string{"read"},
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   120000,
		SessionID:      "s-rt",
		Cwd:            "/tmp",
	})
}

func runtimeTestClock() func() int64 {
	tick := int64(1000)
	return func() int64 {
		now := tick
		tick += 100
		return now
	}
}

func readCall() message.ToolCall {
	return message.ToolCall{ID: "call_1", Name: "read", Arguments: `{"path":"a.txt"}`}
}

func mustSend(t *testing.T, a *Agent, act action.AgentAction) {
	t.Helper()
	if err := a.Send(act); err != nil {
		t.Fatalf("send %s: %v", act.Name(), err)
	}
}

// The fake model: the first call asks for a tool call; after seeing the tool
// result it answers for real. The fake tool returns a text directly.
func toolAgentTable() EffectTable {
	return EffectTable{
		RunAgent: func(_ context.Context, snap state.AgentState, d *Dispatch) error {
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			lastRole := ""
			if n := len(snap.Messages); n > 0 {
				lastRole = snap.Messages[n-1].Role()
			}
			if lastRole == "toolResult" {
				if err := d.Send(action.LlmDeltaAction{Delta: "文件里有两行。"}); err != nil {
					return err
				}
				return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
					Message: message.AssistantPart{
						Content:    []message.Content{message.TextContent("文件里有两行。")},
						StopReason: "stop",
					},
				}})
			}
			if err := d.Send(action.LlmDeltaAction{Delta: "我先读一下。"}); err != nil {
				return err
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content: []message.Content{
						message.TextContent("我先读一下。"),
						message.ToolCallContent(readCall()),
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
				if err := d.Send(action.ToolProgressAction{Data: action.ToolProgressData{
					ToolCallID: call.ID,
					Content:    []message.Content{message.TextContent("reading...")},
				}}); err != nil {
					return err
				}
				if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
					ToolCallID: call.ID, ToolName: call.Name,
					Content: []message.Content{message.TextContent("line1\nline2")},
				}}); err != nil {
					return err
				}
			}
			return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
		},
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

func seedAgent(t *testing.T, table EffectTable) *Agent {
	t.Helper()
	agent := NewAgent(runtimeTestState(), table, runtimeTestClock())
	mustSend(t, agent, action.PromptInitAction{Data: action.PromptInitData{
		SystemPrompt: "你是助手",
		Tools:        []action.PromptToolDefinition{{Name: "read", Description: "读文件", Parameters: "{}"}},
	}})
	mustSend(t, agent, action.ModelInitAction{Spec: action.ModelSpec{
		Provider: "fake", ModelID: "fake-1", ThinkingLevel: "off",
		Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
	}})
	return agent
}

// One user message → tool → final answer → idle, the whole loop closes.
func TestFullLoopCloses(t *testing.T) {
	agent := seedAgent(t, toolAgentTable())
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "看看 a.txt"}})
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopCompleted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	if s.HasOpenTurnNode || s.HasOpenStepNode {
		t.Fatal("containers should be closed")
	}
	// user / assistant(tool calls) / toolResult / assistant(final): four
	// messages.
	if len(s.Messages) != 4 {
		t.Fatalf("messages = %d", len(s.Messages))
	}
	if s.Messages[0].Role() != "user" || s.Messages[1].Role() != "assistant" ||
		s.Messages[2].Role() != "toolResult" {
		t.Fatalf("roles = %v %v %v", s.Messages[0].Role(), s.Messages[1].Role(), s.Messages[2].Role())
	}
	if s.Messages[3].Text() != "文件里有两行。" {
		t.Fatalf("final = %q", s.Messages[3].Text())
	}
	// Two steps: the tool-call step + the final-answer step.
	stats := trace.StatsOf(s.Trace)
	if stats.Turns != 1 || stats.Steps != 2 || stats.ToolCalls != 1 || stats.Errors != 0 {
		t.Fatalf("stats = %+v", stats)
	}
	// The loop really ran the LLM twice (turns counts the current turn).
	if s.Turns != 2 {
		t.Fatalf("turns = %d", s.Turns)
	}
	// Intermediate tool output is cleared at the end; the final value is in
	// messages.
	if len(s.ToolProgress) != 0 {
		t.Fatalf("tool progress = %v", s.ToolProgress)
	}
	if len(s.ToolTimings) != 1 {
		t.Fatalf("tool timings = %v", s.ToolTimings)
	}
	// The rendered tree carries the turn closure points.
	rendered := trace.RenderTree(s.Trace, 0)
	if !strings.Contains(rendered, "turn.start: 回合 1") ||
		!strings.Contains(rendered, "turn.end: 回合 1 结束：模型说完了") ||
		!strings.Contains(rendered, "tool.result: line1") {
		t.Fatalf("rendered =\n%s", rendered)
	}
}

// The first call times out, the second succeeds: retried inside the same step
// container.
func retryTable(attempts *int) EffectTable {
	return EffectTable{
		RunAgent: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			if *attempts == 0 {
				*attempts = 1
				return d.Send(action.LlmFailedAction{Data: action.LlmFailedData{
					Error: "request timeout", Kind: common.KindTimeout,
				}})
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content:    []message.Content{message.TextContent("好了")},
					StopReason: "stop",
				},
			}})
		},
		RunTools:   func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error { return nil },
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

func TestTimeoutRetryStaysInOneStep(t *testing.T) {
	attempts := 0
	agent := seedAgent(t, retryTable(&attempts))
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查"}})
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopCompleted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	stats := trace.StatsOf(s.Trace)
	if stats.Steps != 1 || stats.Errors != 1 || stats.Retries != 1 {
		t.Fatalf("stats = %+v", stats)
	}
}

// The fake model: interrupted mid-turn by a steer once; the later answer sees
// that line.
func steerTable() EffectTable {
	calls := 0
	return EffectTable{
		RunAgent: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			if calls == 0 {
				calls = 1
				// First: with a tool call; the steer cuts in when the batch
				// ends.
				return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
					Message: message.AssistantPart{
						Content: []message.Content{
							message.TextContent("我读一下。"),
							message.ToolCallContent(readCall()),
						},
						StopReason: "toolUse",
					},
				}})
			}
			// Second: it must already see the cut-in line.
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content:    []message.Content{message.TextContent("收到插话。")},
					StopReason: "stop",
				},
			}})
		},
		RunTools: func(_ context.Context, _ state.AgentState, calls []message.ToolCall, d *Dispatch) error {
			// The user cuts in while the tool is running.
			if err := d.Send(action.QueueInputAction{Input: action.QueuedInputAction{
				Text: "换个方向", Kind: common.Steer,
			}}); err != nil {
				return err
			}
			for _, call := range calls {
				if err := d.Send(action.ToolStartAction{Call: call}); err != nil {
					return err
				}
				if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
					ToolCallID: call.ID, ToolName: call.Name,
					Content: []message.Content{message.TextContent("ok")},
				}}); err != nil {
					return err
				}
			}
			return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
		},
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

func TestSteerInsertsBeforeNextLlmCall(t *testing.T) {
	agent := seedAgent(t, steerTable())
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "看看文件"}})
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	// Only one turn: the steer belongs to the current turn.
	stats := trace.StatsOf(s.Trace)
	if stats.Turns != 1 {
		t.Fatalf("turns = %d", stats.Turns)
	}
	var steerTexts []string
	for _, id := range s.Trace.Order {
		node := s.Trace.Nodes[id]
		if queued, _ := trace.MetaGet(node, "queued"); node.Kind == trace.KindUser && queued == "steer" {
			steerTexts = append(steerTexts, node.Label)
		}
	}
	if len(steerTexts) != 1 || !strings.Contains(steerTexts[0], "steer: 换个方向") {
		t.Fatalf("steer nodes = %v", steerTexts)
	}
	// The cut-in line entered the message stream; the model sees it.
	var texts []string
	for _, m := range s.Messages {
		texts = append(texts, m.Text())
	}
	found := false
	for _, text := range texts {
		if text == "换个方向" {
			found = true
		}
	}
	if !found {
		t.Fatalf("texts = %v", texts)
	}
}

// The fake model: no tools in one round; a followUp queued mid-generation.
func followUpTable() EffectTable {
	first := true
	return EffectTable{
		RunAgent: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			if first {
				first = false
				if err := d.Send(action.QueueInputAction{Input: action.QueuedInputAction{
					Text: "接着问一句", Kind: common.FollowUp,
				}}); err != nil {
					return err
				}
				return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
					Message: message.AssistantPart{
						Content:    []message.Content{message.TextContent("第一轮答完。")},
						StopReason: "stop",
					},
				}})
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content:    []message.Content{message.TextContent("第二轮答完。")},
					StopReason: "stop",
				},
			}})
		},
		RunTools:   func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error { return nil },
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
}

func TestFollowUpOpensNewTurn(t *testing.T) {
	agent := seedAgent(t, followUpTable())
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "开始"}})
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	stats := trace.StatsOf(s.Trace)
	// Two turns, two steps (one LLM call each).
	if stats.Turns != 2 || stats.Steps != 2 {
		t.Fatalf("stats = %+v", stats)
	}
	if s.TurnIndex != 2 {
		t.Fatalf("turn index = %d", s.TurnIndex)
	}
	if len(s.FollowUpQueue) != 0 {
		t.Fatalf("follow-up queue = %d", len(s.FollowUpQueue))
	}
	var texts []string
	for _, m := range s.Messages {
		texts = append(texts, m.Text())
	}
	found1, found2 := false, false
	for _, text := range texts {
		if text == "接着问一句" {
			found1 = true
		}
		if text == "第二轮答完。" {
			found2 = true
		}
	}
	if !found1 || !found2 {
		t.Fatalf("texts = %v", texts)
	}
}

// Turn cap: hitting it ends the turn, the tree keeps a stop node.
func TestMaxTurnsStopsWithStopNode(t *testing.T) {
	table := EffectTable{
		RunAgent: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content: []message.Content{
						message.TextContent("再读一次"),
						message.ToolCallContent(readCall()),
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
				if err := d.Send(action.ToolResultAction{Result: message.ToolResultPart{
					ToolCallID: call.ID, ToolName: call.Name,
					Content: []message.Content{message.TextContent("ok")},
				}}); err != nil {
					return err
				}
			}
			return d.Send(action.ToolBatchDoneAction{Count: len(calls)})
		},
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
	cap := 2
	s := state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt:   "",
		ProviderName:   "fake",
		ModelID:        "fake-1",
		ThinkingLevel:  "off",
		ToolNames:      []string{"read"},
		MaxTurns:       &cap,
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   120000,
		SessionID:      "s-cap",
		Cwd:            "/tmp",
	})
	agent := NewAgent(s, table, runtimeTestClock())
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "读到死"}})
	final := agent.State()
	if final.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", final.Phase)
	}
	if final.StopReason == nil || *final.StopReason != common.StopMaxTurns {
		t.Fatalf("stop reason = %v", final.StopReason)
	}
	if final.StopCause == nil || *final.StopCause != common.CauseMaxTurns {
		t.Fatalf("stop cause = %v", final.StopCause)
	}
	// The turn already closed, so search the whole tree for the stop node.
	stopCount := 0
	for _, id := range final.Trace.Order {
		if final.Trace.Nodes[id].Kind == trace.KindStop {
			stopCount++
		}
	}
	if stopCount != 1 {
		t.Fatalf("stop nodes = %d", stopCount)
	}
}

// RunCompact is really awaited; when done comes back the history swaps
// wholesale.
func TestCompactEffectAwaited(t *testing.T) {
	base := runtimeTestState()
	base.Messages = []message.Message{
		message.UserTextMessage("第一问", 1),
		message.AssistantTextMessage("第一答", "stop", 2),
		message.UserTextMessage("第二问", 3),
		message.AssistantTextMessage("第二答", "stop", 4),
	}
	table := EffectTable{
		RunAgent: func(context.Context, state.AgentState, *Dispatch) error { return nil },
		RunTools: func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error {
			return nil
		},
		RunCompact: func(_ context.Context, snap state.AgentState, d *Dispatch) error {
			return d.Send(action.CompactDoneAction{Data: action.CompactDoneData{
				Messages:        []message.Message{compact.BuildSummaryMessage("摘要", 100, 90)},
				Summary:         "摘要",
				TokensBefore:    100,
				SummarizedCount: len(snap.Messages) - 1,
				KeptCount:       1,
			}})
		},
	}
	agent := NewAgent(base, table, runtimeTestClock())
	// The default keepRecent dwarfs the whole history → nothing to compact,
	// the effect is not called... then the settings change makes it runnable.
	if err := agent.Send(action.CompactSettingsChangedAction{Settings: compact.Settings{
		Enabled: true, ReserveTokens: 100, KeepRecentTokens: 1,
	}}); err != nil {
		t.Fatal(err)
	}
	mustSend(t, agent, action.CompactRequestAction{Reason: compact.ReasonManual})
	next := agent.State()
	if next.Compacting {
		t.Fatal("compaction should be done")
	}
	if next.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", next.Phase)
	}
	if len(next.Messages) != 1 || !compact.IsSummaryMessage(next.Messages[0]) {
		t.Fatalf("messages = %v", next.Messages)
	}
	if next.CompactionEpoch != 1 {
		t.Fatalf("epoch = %d", next.CompactionEpoch)
	}
	if next.LastCompaction == nil || next.LastCompaction.Reason != compact.ReasonManual {
		t.Fatalf("last compaction = %+v", next.LastCompaction)
	}
}

// dispatch_ui reduces UI events synchronously: no queueing, no budget cost,
// observer fires as usual.
func TestDispatchUiSynchronous(t *testing.T) {
	agent := seedAgent(t, NoopEffectTable())
	var seen []string
	agent.Observe(func(a action.AgentAction, _ state.AgentState) {
		seen = append(seen, a.Name())
	})
	budgetBefore := agent.BudgetLeft()
	if err := agent.DispatchUI(action.UiAction{Event: action.PageToggledEvent{}}); err != nil {
		t.Fatal(err)
	}
	if err := agent.DispatchUI(action.UiAction{Event: action.ScrolledEvent{Pane: action.UiTrace, Delta: 7}}); err != nil {
		t.Fatal(err)
	}
	s := agent.State()
	if s.Ui.Page != action.UiTrace {
		t.Fatalf("page = %v", s.Ui.Page)
	}
	if s.Ui.TraceScroll != 7 {
		t.Fatalf("trace scroll = %d", s.Ui.TraceScroll)
	}
	// The external queue was never occupied by UI events: a later send's
	// action still waits at the queue head.
	if agent.Pending() {
		t.Fatal("nothing should be pending")
	}
	if len(seen) != 2 || seen[0] != "ui.page" || seen[1] != "ui.scroll" {
		t.Fatalf("seen = %v", seen)
	}
	// The anti-livelock budget is the loop's own fuse; user keys never burn
	// it.
	if agent.BudgetLeft() != budgetBefore {
		t.Fatalf("budget = %d, want %d", agent.BudgetLeft(), budgetBefore)
	}
	// Mid-generation (an effect waiting in deferred) the UI still updates:
	// dispatch_ui doesn't touch deferred.
	agent.Enqueue(action.UserMessageAction{Input: action.UserInput{Text: "跑一轮"}})
	if err := agent.DispatchUI(action.UiAction{Event: action.ExpandToggledEvent{}}); err != nil {
		t.Fatal(err)
	}
	if !agent.State().Ui.Expanded {
		t.Fatal("should be expanded")
	}
}

// ─── the async event sink (extension turn_* hooks take this path) ──────────

func TestEventSinkOrdering(t *testing.T) {
	order := ""
	table := EffectTable{
		RunAgent: func(_ context.Context, _ state.AgentState, d *Dispatch) error {
			order += "|agent"
			if err := d.Send(action.LlmStartedAction{}); err != nil {
				return err
			}
			return d.Send(action.LlmDoneAction{Data: action.LlmDoneData{
				Message: message.AssistantPart{
					Content:    []message.Content{message.TextContent("好了")},
					StopReason: "stop",
				},
			}})
		},
		RunTools:   func(context.Context, state.AgentState, []message.ToolCall, *Dispatch) error { return nil },
		RunCompact: func(context.Context, state.AgentState, *Dispatch) error { return nil },
	}
	agent := seedAgent(t, table)
	agent.DeliverActions(func(a action.AgentAction) {
		switch a.(type) {
		case action.TurnStartAction:
			order += "|turn_start"
		case action.TurnEndAction:
			order += "|turn_end"
		}
	})
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "跑一轮"}})
	if order != "|turn_start|agent|turn_end" {
		t.Fatalf("order = %q", order)
	}
	if agent.State().Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", agent.State().Phase)
	}
}

func TestEventSinkFailureDoesNotHurtLoop(t *testing.T) {
	seen := 0
	agent := seedAgent(t, toolAgentTable())
	agent.DeliverActions(func(a action.AgentAction) {
		if _, ok := a.(action.TurnStartAction); ok {
			panic("钩子炸了")
		}
		seen++
	})
	// A panicking hook must not take the loop down: recover around the send.
	func() {
		defer func() {
			if r := recover(); r != nil {
				t.Logf("hook panic recovered: %v", r)
			}
		}()
		_ = agent.Send(action.UserMessageAction{Input: action.UserInput{Text: "看看 a.txt"}})
	}()
	// The loop still ran to the end (tool batch + final answer); the failure
	// stayed in the hook's slot.
	s := agent.State()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if len(s.Messages) != 4 {
		t.Fatalf("messages = %d", len(s.Messages))
	}
	if seen <= 0 {
		t.Fatal("other events should still deliver")
	}
}

// obs-4 (R7 observation): budget exhaustion — the budget burns one unit per
// reduced action (ReduceInline's SessionPersisted included), and at zero
// pump/reduce_inline fail with ErrBudgetExhausted: the loop dies on the spot,
// state stops advancing, and there is no recovery (the budget is never
// refilled). Caller contract: the CLI's send catches (error exit); the web
// pump task has no catch — exhaustion ends the pump task with the error and
// the service stops taking input. A theoretical ceiling for extra-long
// sessions, documented on NewAgent.
func TestBudgetExhaustionKillsLoop(t *testing.T) {
	agent := seedAgent(t, NoopEffectTable())
	agent.setBudget(2)
	// Going to work: user reduces (2→1) → turn.start (1→0) → at step.start
	// the budget hits zero, Run hands the error to the caller.
	agent.Enqueue(action.UserMessageAction{Input: action.UserInput{Text: "一"}})
	raised := false
	if err := agent.Run(); err != nil {
		if errors.Is(err, ErrBudgetExhausted) {
			raised = true
		} else {
			t.Fatalf("run: %v", err)
		}
	}
	if !raised {
		t.Fatal("budget exhaustion should raise")
	}
	// State advanced only up to the failure point: user is in messages, the
	// turn stalled at thinking.
	if len(agent.State().Messages) != 1 {
		t.Fatalf("messages = %d", len(agent.State().Messages))
	}
	if agent.State().Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", agent.State().Phase)
	}
	// Any later reduction (queued, reduce_inline) fails the same way; the
	// loop cannot recover.
	agent.Enqueue(action.UserMessageAction{Input: action.UserInput{Text: "二"}})
	raisedAgain := false
	if err := agent.Run(); err != nil && errors.Is(err, ErrBudgetExhausted) {
		raisedAgain = true
	}
	if !raisedAgain {
		t.Fatal("later reductions must fail too")
	}
	if len(agent.State().Messages) != 1 {
		t.Fatalf("messages = %d", len(agent.State().Messages))
	}
	if err := agent.ReduceInline(action.SessionPersistedAction{}); !errors.Is(err, ErrBudgetExhausted) {
		t.Fatalf("reduce inline: %v", err)
	}
}

// F3: concurrent drivers are serialized on runMu — N goroutines Send-ing
// pure state actions all land, in no particular order, with no interleaved
// reduction (the counter and the loop stay consistent). -race gives this its
// real teeth in CI.
func TestConcurrentRunsAreSerialized(t *testing.T) {
	agent := seedAgent(t, NoopEffectTable())
	baseline := agent.Processed() // PromptInit + ModelInit
	const workers = 8
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(seq int) {
			defer wg.Done()
			errs <- agent.Send(action.SessionPersistedAction{UpToSeq: seq + 1})
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatalf("send: %v", err)
		}
	}
	s := agent.State()
	if s.PersistedSeq != workers {
		t.Fatalf("persisted seq = %d, want %d", s.PersistedSeq, workers)
	}
	if got := agent.Processed(); got != baseline+workers {
		t.Fatalf("processed = %d, want %d", got, baseline+workers)
	}
	if agent.Pending() || agent.Busy() {
		t.Fatal("loop should be quiescent")
	}
}

// F4: the event sink may call back into the agent (Enqueue) during delivery —
// delivery happens outside the agent lock, so the re-entrant enqueue cannot
// self-deadlock (the regression the drainEvents restructure fixed).
func TestEventSinkCanEnqueueDuringDelivery(t *testing.T) {
	agent := seedAgent(t, NoopEffectTable())
	armed := true
	agent.DeliverActions(func(a action.AgentAction) {
		if _, ok := a.(action.SessionPersistedAction); ok && armed {
			armed = false
			agent.Enqueue(action.SessionPersistedAction{UpToSeq: 99})
		}
	})
	mustSend(t, agent, action.SessionPersistedAction{UpToSeq: 5})
	// The enqueued action reduced in the same drain cycle (its effect lands
	// on state) — and the test returned at all, i.e. no deadlock.
	if got := agent.State().PersistedSeq; got != 99 {
		t.Fatalf("persisted seq = %d, want 99", got)
	}
}
