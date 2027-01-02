// Async-safety scenario regression: race and interruption paths.
// Ported from core/loop/async_safety_wbtest.mbt (frozen baseline).
//
// Borrowing vHarness (arXiv 2612.20556)'s discipline, the kernel's explicit
// properties, each scenario test = "inject one action at some timing, then
// assert the properties still hold":
//
//	P1 (result pairing): every toolCall pairs with exactly one same-id
//	    toolResult; duplicates ignored, no second entry.
//	P2 (cancel completeness): after abort.request no new LLM call starts;
//	    queued followUp / steer are not auto-delivered; the turn ends
//	    TurnAborted and the tree keeps a stop node.
//	P3 (interrupt safety): actions enter only at boundaries
//	    (run-to-completion dispatch); after any injection point the message
//	    sequence stays protocol-legal.
//	P4 (protocol legality): every toolCall block in messages has a matching
//	    toolResult, in order — the next request never turns illegal over a
//	    half tool call.
//
// These are pure-function-layer assertions: no effects attached; races are
// modeled by injecting actions in a chosen order. The effect-side hooks
// (should_abort / process kills) are the provider and tools tests' job.
package loop

import (
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

func safetyState() state.AgentState {
	return state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt:   "你是助手",
		ProviderName:   "demo",
		ModelID:        "demo-1",
		ThinkingLevel:  "off",
		ToolNames:      []string{"read"},
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   120000,
		SessionID:      "s-safety",
		Cwd:            "/tmp",
	})
}

func safetyLoaded() state.AgentState {
	s, _ := Reduce(safetyState(),
		action.PromptInitAction{Data: action.PromptInitData{SystemPrompt: "你是助手"}}, 10)
	s, _ = Reduce(s, action.ModelInitAction{Spec: action.ModelSpec{
		Provider: "demo", ModelID: "demo-1", ThinkingLevel: "off",
		Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
	}}, 11)
	return s
}

func safetyCall(id string) message.ToolCall {
	return message.ToolCall{ID: id, Name: "read", Arguments: `{"path":"a.md"}`}
}

func safetyResult(id string, isError bool) message.ToolResultPart {
	text := "内容"
	if isError {
		text = "用户中断"
	}
	return message.ToolResultPart{
		ToolCallID: id, ToolName: "read",
		Content: []message.Content{message.TextContent(text)},
		IsError: isError,
	}
}

func queuedSteer(text string) action.QueuedInputAction {
	return action.QueuedInputAction{Text: text, Kind: common.Steer}
}

// P4 / P1: message protocol legality — every toolCall block has a matching
// and EARLIER toolResult; no call goes result-less. This is the sequence sent
// to the model; broken = illegal request.
func assertProtocolLegal(t *testing.T, s state.AgentState) {
	t.Helper()
	var open []string
	for _, m := range s.Messages {
		if m.Kind == message.KindAssistant {
			for _, block := range m.Assistant.Content {
				if block.Kind == message.ContentToolCall {
					open = append(open, block.Call.ID)
				}
			}
			continue
		}
		if m.Kind == message.KindToolResult {
			// The result pairs with an unfinished call (call first, result
			// after, exactly once).
			found := false
			for i, id := range open {
				if id == m.Result.ToolCallID {
					found = true
					open = append(open[:i], open[i+1:]...)
					break
				}
			}
			if !found {
				t.Fatalf("P4 violated: unpaired result id=%s", m.Result.ToolCallID)
			}
		}
	}
	if len(open) != 0 {
		t.Fatalf("P4 violated: %d calls without results %v", len(open), open)
	}
}

// P2's machine-checkable form: the turn has ended and the outcome is "the
// user interrupted".
func assertTurnAborted(t *testing.T, s state.AgentState) {
	t.Helper()
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopAborted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	if s.StopCause == nil || *s.StopCause != common.CauseUser {
		t.Fatalf("stop cause = %v", s.StopCause)
	}
	// The turn container closes on turn.end (each scenario asserts that
	// itself).
}

func llmDoneWithTools(id string) action.AgentAction {
	return action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content: []message.Content{
				message.TextContent("我看一下"),
				message.ToolCallContent(safetyCall(id)),
			},
			StopReason: "toolUse",
		},
	}}
}

// ── scenario 1: abort arrives mid-batch, the batch still finishes ──
//
// Symptom history (pre-fix): after tool.batch.done wiring kept going
// start_step → agent.run, burning one more LLM request (cut by should_abort
// immediately), plus one aborted node on the tree; with a hook-less effect
// table (demo / remote tables) the turn even ran to completion.
func TestAbortThroughToolBatch(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, user("查一下"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, llmDoneWithTools("call_1"), 104)
	if s.Phase != common.PhaseCallingTools {
		t.Fatalf("phase = %v", s.Phase)
	}
	s, _ = Reduce(s, action.ToolStartAction{Call: safetyCall("call_1")}, 105)
	// The user presses Esc: the kernel sees abort.request.
	s, cmds := Reduce(s, action.AbortRequestAction{}, 106)
	if !s.Aborted {
		t.Fatal("abort should be flagged")
	}
	// abort.request itself fires no command: the real cut is effect-side.
	assertCmdNames(t, cmds)
	// The batch still finishes (hook-less effect side, or the interruption
	// landed after the last tool).
	s, _ = Reduce(s, action.ToolResultAction{Result: safetyResult("call_1", false)}, 107)
	s, cmds = Reduce(s, action.ToolBatchDoneAction{Count: 1}, 108)
	assertTurnAborted(t, s)
	// Close shop: only turn.end, never a new run-agent.
	assertCmdNames(t, cmds, "action:turn.end")
	assertProtocolLegal(t, s)
	s, _ = Reduce(s, action.TurnEndAction{}, 109)
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.TotalSteps != 1 {
		t.Fatalf("total steps = %d", s.TotalSteps)
	}
	// The tree keeps a stop node, the reason is on it.
	kinds := traceKinds(s)
	found := false
	for _, k := range kinds {
		if k == trace.KindStop {
			found = true
		}
	}
	if !found {
		t.Fatalf("kinds = %v", kinds)
	}
}

// ── scenario 2: after an interruption the queue is not auto-delivered ──
//
// Symptom history (pre-fix): the user pressed Esc, and turn.end's transition
// still delivered the queued followUp / steer and auto-opened a new turn —
// the user said STOP and the system kept running.
func TestInterruptWithholdsQueues(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, user("第一句"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	// A steer queued mid-generation, then Esc.
	s, _ = Reduce(s, action.QueueInputAction{Input: queuedSteer("生成中插的话")}, 104)
	s, _ = Reduce(s, action.AbortRequestAction{}, 105)
	// The model hands back the partial message as aborted (pi: the user sees
	// where it stopped).
	s, _ = Reduce(s, llmDone([]message.Content{message.TextContent("半截…")}, "aborted", nil), 106)
	s, _ = Reduce(s, action.TurnEndAction{}, 107)
	assertTurnAborted(t, s)
	// The queue untouched: the line stays queued for the user to decide (Esc
	// takes it back / /continue restarts).
	if len(s.SteerQueue) != 1 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if len(s.FollowUpQueue) != 0 {
		t.Fatalf("follow-up queue = %d", len(s.FollowUpQueue))
	}
	// No new turn container opened.
	if s.HasOpenTurnNode {
		t.Fatal("no new turn should open")
	}
}

// ── scenario 3: steer arrives while tools execute (normal race, no abort) ──
//
// Steer's normal delivery moment is tool.batch.done; on arrival it must sit
// in the queue, and after the batch the steer delivers BEFORE the next step —
// wrong order would run an LLM round before the model saw the new line.
func TestSteerDeliversBeforeNextStep(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, user("第一句"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, llmDoneWithTools("call_1"), 104)
	s, _ = Reduce(s, action.ToolStartAction{Call: safetyCall("call_1")}, 105)
	// The user cuts in while the tool is still running: queued, not
	// delivered immediately.
	s, _ = Reduce(s, action.QueueInputAction{Input: queuedSteer("补充一句")}, 106)
	if len(s.SteerQueue) != 1 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	s, _ = Reduce(s, action.ToolResultAction{Result: safetyResult("call_1", false)}, 107)
	s, cmds := Reduce(s, action.ToolBatchDoneAction{Count: 1}, 108)
	// Steer first: deliver it, not an empty step.
	assertCmdNames(t, cmds, "action:queue.delivered")
	assertProtocolLegal(t, s)
}

// ── scenario 4: duplicate toolResult (P1) ──
//
// The same id's result arrives twice: the second is ignored. One call, one
// result in the message sequence — the model seeing two same-id results is
// protocol-illegal.
func TestDuplicateToolResultIgnored(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, user("查一下"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, llmDoneWithTools("call_1"), 104)
	s, _ = Reduce(s, action.ToolStartAction{Call: safetyCall("call_1")}, 105)
	s, _ = Reduce(s, action.ToolResultAction{Result: safetyResult("call_1", false)}, 106)
	before := len(s.Messages)
	// Stale resend (effect retry / queue jitter):
	s, _ = Reduce(s, action.ToolResultAction{Result: safetyResult("call_1", false)}, 107)
	if len(s.Messages) != before {
		t.Fatalf("messages = %d, want %d", len(s.Messages), before)
	}
	assertProtocolLegal(t, s)
}

// ── scenario 5: abort lands when no tool is running, batch only wrapping up ──
//
// The interruption lands after the last tool: batch.done still closes shop
// (a stop node on the tree), never depending on an effect-side llm.failed
// fallback.
func TestAbortAtBatchTail(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, user("查一下"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, llmDoneWithTools("call_1"), 104)
	s, _ = Reduce(s, action.ToolStartAction{Call: safetyCall("call_1")}, 105)
	s, _ = Reduce(s, action.ToolResultAction{Result: safetyResult("call_1", false)}, 106)
	// Esc while the result is in but batch.done has not arrived:
	s, _ = Reduce(s, action.AbortRequestAction{}, 107)
	s, cmds := Reduce(s, action.ToolBatchDoneAction{Count: 1}, 108)
	assertTurnAborted(t, s)
	assertCmdNames(t, cmds, "action:turn.end")
	assertProtocolLegal(t, s)
}

// ── scenario 6: an idle abort.request (noise event) ──
//
// An interruption at idle only records the flag and breaks nothing; the next
// turn clears the flag on start.
func TestIdleAbortIsHarmless(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, action.AbortRequestAction{}, 100)
	if !s.Aborted {
		t.Fatal("abort should be flagged")
	}
	s, _ = Reduce(s, user("新的话"), 101)
	// user.message's transition clears the flag: this turn must not be
	// killed by the previous Esc.
	if s.Aborted {
		t.Fatal("abort flag should be cleared")
	}
	if s.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", s.Phase)
	}
}

// ── scenario 7: interruption + followUp queued ──
//
// followUp obeys the same rule as steer: stay queued after an interruption,
// no automatic new turn.
func TestInterruptWithholdsFollowUp(t *testing.T) {
	s := safetyLoaded()
	s, _ = Reduce(s, user("第一句"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, action.AbortRequestAction{}, 104)
	followup := action.QueuedInputAction{Text: "答完再问一句", Kind: common.FollowUp}
	s, _ = Reduce(s, action.QueueInputAction{Input: followup}, 105)
	s, _ = Reduce(s, llmDone([]message.Content{message.TextContent("半截…")}, "aborted", nil), 106)
	s, _ = Reduce(s, action.TurnEndAction{}, 107)
	assertTurnAborted(t, s)
	if len(s.FollowUpQueue) != 1 {
		t.Fatalf("follow-up queue = %d", len(s.FollowUpQueue))
	}
}
