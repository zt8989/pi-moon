// The rest of the loop_wbtest.mbt port: queues, UI events, W3 double-send,
// obs-1 abort marking.
package loop

import (
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// steer delivers at turn end too (the path where the model calls no tools
// and just finishes).
func TestSteerDeliversAtTurnEnd(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("写点什么"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	// A steer typed mid-generation: queued, the turn keeps running.
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{
		Text: "顺便说一句", Kind: common.Steer,
	}}, 104)
	if len(s.SteerQueue) != 1 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if s.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", s.Phase)
	}
	// The model just finishes (no tool batch) → llm.done closes the step,
	// idle.
	s, cmds := Reduce(s, llmDone([]message.Content{message.TextContent("说完了")}, "stop", nil), 106)
	assertCmdNames(t, cmds, "action:turn.end")
	// turn.end MUST deliver the steer and open a new turn — otherwise it
	// sits in the queue forever.
	s, _ = Reduce(s, action.TurnEndAction{}, 107)
	if len(s.SteerQueue) != 0 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if s.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", s.Phase)
	}
	if !s.HasOpenTurnNode {
		t.Fatal("a new turn container should be open")
	}
	if s.TurnIndex != 2 {
		t.Fatalf("turn index = %d", s.TurnIndex)
	}
	last := s.Messages[len(s.Messages)-1]
	if last.Kind != message.KindUser || last.User.Content[0].Text != "顺便说一句" {
		t.Fatalf("last message = %+v", last)
	}
}

// obs-1 (R7 observation O1): the provider hands back a partial message with
// stop_reason=aborted while AbortRequest is still unreduced (the pump stuck
// on the running effect; /api/abort could only enqueue it) — turn.end must
// not deliver the queued steer as a new turn. After the fix, llm.done
// (aborted) records the abort in state, turn.end takes the "don't deliver on
// interrupt" branch and the queue stays untouched.
func TestLlmDoneAbortedSetsFlagAndWithholdsQueue(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("写点什么"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	// A steer queued mid-generation (not yet delivered), no AbortRequest
	// reduced.
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{
		Text: "中断前插的话", Kind: common.Steer,
	}}, 104)
	if len(s.SteerQueue) != 1 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if s.Aborted {
		t.Fatal("abort should not be flagged yet")
	}
	// The provider polled the interruption and hands back the partial
	// message with stop_reason=aborted.
	s, cmds := Reduce(s, llmDone([]message.Content{message.TextContent("半截")}, "aborted", nil), 106)
	assertCmdNames(t, cmds, "action:turn.end")
	// The abort flag is already true inside llm.done (pre-fix: still false).
	if !s.Aborted {
		t.Fatal("aborted flag should be set")
	}
	// turn.end takes the "don't deliver on interrupt" branch: the steer
	// stays queued, no new turn opens.
	s, _ = Reduce(s, action.TurnEndAction{}, 107)
	if len(s.SteerQueue) != 1 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if s.TurnIndex != 1 {
		t.Fatalf("turn index = %d", s.TurnIndex)
	}
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.HasOpenTurnNode {
		t.Fatal("turn should be closed")
	}
}

// UI events only change state.ui; trace / phase / messages untouched.
func TestUiEventsOnlyTouchUiState(t *testing.T) {
	s := loopTestLoaded()
	s, cmds := Reduce(s, user("查一下"), 100)
	nodesBefore := len(s.Trace.Order)
	messagesBefore := len(s.Messages)
	assertCmdNames(t, cmds, "action:turn.start")
	// Page flip, scroll, expand, picker: wiring fires no Cmds at all.
	events := []action.UiEvent{
		action.PageToggledEvent{},
		action.ScrolledEvent{Pane: action.UiTrace, Delta: 40},
		action.ExpandToggledEvent{},
		action.PickerMovedEvent{Delta: 3},
		action.ScrollEndEvent{Pane: action.UiChat},
	}
	current := s
	for _, event := range events {
		next, eventCmds := Reduce(current, action.UiAction{Event: event}, 101)
		assertCmdNames(t, eventCmds)
		// No tree nodes: the persister writes by tree, and what's absent
		// from the tree can't be written.
		if len(next.Trace.Order) != nodesBefore {
			t.Fatalf("trace order = %d, want %d", len(next.Trace.Order), nodesBefore)
		}
		if len(next.Messages) != messagesBefore {
			t.Fatalf("messages = %d", len(next.Messages))
		}
		current = next
	}
	if current.Ui.Page != action.UiTrace {
		t.Fatal("page should be trace")
	}
	if current.Ui.TraceScroll <= 0 {
		t.Fatalf("trace scroll = %d", current.Ui.TraceScroll)
	}
	if !current.Ui.Expanded {
		t.Fatal("should be expanded")
	}
	if current.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", current.Phase)
	}
}

// UI events: page / scroll semantics match the old implementation (0 = follow
// bottom, Home jumps to top).
func TestUiScrollSemantics(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, action.UiAction{Event: action.ScrolledEvent{Pane: action.UiChat, Delta: 30}}, 100)
	if s.Ui.ChatScroll != 30 {
		t.Fatalf("chat scroll = %d", s.Ui.ChatScroll)
	}
	// Scrolling down never passes the bottom.
	s, _ = Reduce(s, action.UiAction{Event: action.ScrolledEvent{Pane: action.UiChat, Delta: -100}}, 101)
	if s.Ui.ChatScroll != 0 {
		t.Fatalf("chat scroll = %d", s.Ui.ChatScroll)
	}
	s, _ = Reduce(s, action.UiAction{Event: action.ScrollHomeEvent{Pane: action.UiChat}}, 102)
	if s.Ui.ChatScroll <= 1000 {
		t.Fatalf("chat scroll = %d", s.Ui.ChatScroll)
	}
	// The two pages' scrolls are independent.
	_, _ = Reduce(s, action.UiAction{Event: action.ScrolledEvent{Pane: action.UiTrace, Delta: 5}}, 103)
	s, _ = Reduce(s, action.UiAction{Event: action.ScrollEndEvent{Pane: action.UiChat}}, 104)
	if s.Ui.ChatScroll != 0 || s.Ui.Page != action.UiChat {
		t.Fatalf("ui = %+v", s.Ui)
	}
	s, _ = Reduce(s, action.UiAction{Event: action.PageToggledEvent{}}, 105)
	if s.Ui.Page != action.UiTrace {
		t.Fatalf("page = %v", s.Ui.Page)
	}
}

// UI picker: open, clamped movement, close; moving without a picker is a
// no-op.
func TestUiPickerSemantics(t *testing.T) {
	s := loopTestLoaded()
	items := []action.UiPickerItem{
		{Label: "a", Provider: "p", ModelID: "m1"},
		{Label: "b", Provider: "p", ModelID: "m2"},
	}
	s, _ = Reduce(s, action.UiAction{Event: action.PickerOpenedEvent{Data: action.UiPickerData{
		Kind: action.ModelPicker, Title: "选择模型", Items: items, Selected: 0,
	}}}, 100)
	if s.Ui.Picker == nil || s.Ui.Picker.Selected != 0 {
		t.Fatalf("picker = %+v", s.Ui.Picker)
	}
	_, _ = Reduce(s, action.UiAction{Event: action.PickerMovedEvent{Delta: 1}}, 101)
	s, _ = Reduce(s, action.UiAction{Event: action.PickerMovedEvent{Delta: 1}}, 102)
	// Only two rows: moving further clamps on the last one.
	if s.Ui.Picker == nil || s.Ui.Picker.Selected != 1 {
		t.Fatalf("picker = %+v", s.Ui.Picker)
	}
	s, _ = Reduce(s, action.UiAction{Event: action.PickerMovedEvent{Delta: -99}}, 103)
	if s.Ui.Picker.Selected != 0 {
		t.Fatalf("selected = %d", s.Ui.Picker.Selected)
	}
	// Home / End pass huge values: compare before adding, never overflow.
	s, _ = Reduce(s, action.UiAction{Event: action.PickerMovedEvent{Delta: 2147483647}}, 104)
	if s.Ui.Picker.Selected != 1 {
		t.Fatalf("selected = %d", s.Ui.Picker.Selected)
	}
	s, _ = Reduce(s, action.UiAction{Event: action.PickerMovedEvent{Delta: -2147483647}}, 105)
	if s.Ui.Picker.Selected != 0 {
		t.Fatalf("selected = %d", s.Ui.Picker.Selected)
	}
	s, _ = Reduce(s, action.UiAction{Event: action.PickerClosedEvent{}}, 106)
	if s.Ui.Picker != nil {
		t.Fatal("picker should be closed")
	}
	s, _ = Reduce(s, action.UiAction{Event: action.PickerMovedEvent{Delta: 1}}, 107)
	if s.Ui.Picker != nil {
		t.Fatal("picker should stay closed")
	}
}

// SessionRestored keeps page / expanded; scroll and pickers zero.
func TestSessionRestoredKeepsPageZeroesViewport(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, action.UiAction{Event: action.PickerOpenedEvent{Data: action.UiPickerData{
		Kind: action.ThinkingPicker, Title: "思考级别", Selected: 0,
	}}}, 100)
	s, _ = Reduce(s, action.UiAction{Event: action.PageToggledEvent{}}, 101)
	s, _ = Reduce(s, action.UiAction{Event: action.ScrolledEvent{Pane: action.UiTrace, Delta: 9}}, 102)
	restored, _ := Reduce(s, action.SessionRestoredAction{Data: action.SessionRestoredData{
		Prompt: action.PromptInitData{SystemPrompt: "你是助手"},
		Model: action.ModelSpec{
			Provider: "demo", ModelID: "demo-1", ThinkingLevel: "off",
			Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
		},
		Messages: []message.Message{message.UserTextMessage("旧会话", 1)},
		Trace:    s.Trace,
	}}, 103)
	if restored.Ui.Page != action.UiTrace {
		t.Fatalf("page = %v", restored.Ui.Page)
	}
	if restored.Ui.ChatScroll != 0 || restored.Ui.TraceScroll != 0 {
		t.Fatalf("ui = %+v", restored.Ui)
	}
	if restored.Ui.Picker != nil {
		t.Fatal("picker should be closed")
	}
}

// R8-m3: QueueClear no longer silently evaporates — every queued input
// leaves an Aborted trace node (full text in detail, not in messages, no
// Cmds), queues empty; an empty queue is a pure no-op.
func TestQueueClearLeavesTraceMarks(t *testing.T) {
	s := loopTestLoaded()
	// Inputs queue only while a turn is running (phase ≠ idle).
	s, _ = Reduce(s, user("先跑起来的回合"), 20)
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{Text: "排队 steer 的话", Kind: common.Steer}}, 21)
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{Text: "排队 followUp 的话", Kind: common.FollowUp}}, 22)
	if len(s.SteerQueue) != 1 || len(s.FollowUpQueue) != 1 {
		t.Fatalf("queues = %d/%d", len(s.SteerQueue), len(s.FollowUpQueue))
	}
	messagesBefore := len(s.Messages)
	nodesBefore := len(s.Trace.Order)
	next, cmds := Reduce(s, action.QueueClearAction{}, 23)
	assertCmdNames(t, cmds)
	if len(next.SteerQueue) != 0 || len(next.FollowUpQueue) != 0 {
		t.Fatal("queues should be empty")
	}
	// Not into messages: those lines never reached the model, and a resume
	// must not conjure them into the context.
	if len(next.Messages) != messagesBefore {
		t.Fatalf("messages = %d", len(next.Messages))
	}
	// Exactly two new nodes, both aborted user nodes, detail = full text.
	if len(next.Trace.Order) != nodesBefore+2 {
		t.Fatalf("trace order = %d, want %d", len(next.Trace.Order), nodesBefore+2)
	}
	var seen []string
	for _, id := range next.Trace.Order {
		node, ok := next.Trace.Nodes[id]
		if !ok {
			continue
		}
		if node.Status == trace.StatusAborted && node.Kind == trace.KindUser {
			seen = append(seen, node.Detail)
			if queued, _ := trace.MetaGet(node, "undelivered"); queued != "true" {
				t.Fatalf("meta = %v", node.Meta)
			}
		}
	}
	if len(seen) != 2 {
		t.Fatalf("seen = %v", seen)
	}
	foundSteer, foundFollow := false, false
	for _, text := range seen {
		if text == "排队 steer 的话" {
			foundSteer = true
		}
		if text == "排队 followUp 的话" {
			foundFollow = true
		}
	}
	if !foundSteer || !foundFollow {
		t.Fatalf("seen = %v", seen)
	}
	// Empty queue: no-op, no nodes (the same state returns).
	empty, cmds2 := Reduce(next, action.QueueClearAction{}, 24)
	assertCmdNames(t, cmds2)
	if len(empty.Trace.Order) != len(next.Trace.Order) {
		t.Fatal("empty clear must not touch the tree")
	}
}

// W3: the second send of an idle 0ms double-fire — both UserMessages enqueue
// before the pump reduces the first; reducing the second sees phase ==
// Thinking. Pre-fix the phase guard returned it unchanged: messages / trace /
// file all missed it while SSE and HTTP both claimed success. Post-fix it
// queues as steer, same shape as QueueInput's running branch.
func TestW3UserMessageQueuesAsSteer(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("双发第一条"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	if !s.HasOpenTurnNode {
		t.Fatal("turn should be open")
	}
	// The second arrives with the turn running: queue as steer (pre-fix:
	// returned unchanged, evaporated).
	next, cmds := Reduce(s, user("双发第二条"), 103)
	if len(next.SteerQueue) != 1 || next.SteerQueue[0].Text != "双发第二条" {
		t.Fatalf("steer queue = %+v", next.SteerQueue)
	}
	// Not directly into messages: delivery fills it in at its moment (same
	// shape as QueueInput's running branch).
	if len(next.Messages) != 1 {
		t.Fatalf("messages = %d", len(next.Messages))
	}
	// The wiring's turn.start redispatch is blocked by the re-entry guard —
	// no extra turn.
	assertCmdNames(t, cmds, "action:turn.start")
	after, _ := Reduce(next, action.TurnStartAction{}, 104)
	if StateFingerprint(after) != StateFingerprint(next) {
		t.Fatal("turn.start should be a no-op here")
	}
	// The model finishes → turn.end delivers the steer, second turn opens.
	s, _ = Reduce(next, llmDone([]message.Content{message.TextContent("第一答")}, "stop", nil), 106)
	s, _ = Reduce(s, action.TurnEndAction{}, 107)
	if len(s.SteerQueue) != 0 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if s.TurnIndex != 2 {
		t.Fatalf("turn index = %d", s.TurnIndex)
	}
	// u1, a1, the delivered u2 — no half tool call at the tail, repair is a
	// no-op.
	if len(s.Messages) != 3 {
		t.Fatalf("messages = %d", len(s.Messages))
	}
	last := s.Messages[len(s.Messages)-1]
	if last.Kind != message.KindUser || last.User.Content[0].Text != "双发第二条" {
		t.Fatalf("last message = %+v", last)
	}
}

// W3's guard does not widen: the compacting rejection stays — compaction
// swaps messages wholesale, and a line slipping in first would be swapped
// away with the summary.
func TestW3CompactingStillRejects(t *testing.T) {
	s := loopTestLoaded()
	s.Compacting = true
	next, _ := Reduce(s, user("压缩中的话"), 100)
	if len(next.SteerQueue) != 0 {
		t.Fatalf("steer queue = %d", len(next.SteerQueue))
	}
	if len(next.Messages) != 0 {
		t.Fatalf("messages = %d", len(next.Messages))
	}
	if len(next.Trace.Order) != len(s.Trace.Order) {
		t.Fatal("trace must not grow")
	}
}

// W3's zombie close: a delivered line after a zombie close must repair the
// tail first — a tool batch is running when a late duplicate llm.done is
// rejected by the phase guard but wiring still fires turn.end; a queued
// steer / the double-fire second line would deliver as a new turn. The
// previous turn's half tool call must get its "tool gave no result" result,
// or the next request is an illegal message sequence (mc deep path P-Idle).
func TestW3ZombieCloseRepairsTail(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("第一问"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	// A reply with tool calls → calling-tools, the batch is running (the
	// effect-table-dropped shape the mc tests simulate = batch interrupted).
	s, _ = Reduce(s, llmDone([]message.Content{
		message.TextContent("t"),
		message.ToolCallContent(message.ToolCall{ID: "c1", Name: "read", Arguments: "{}"}),
	}, "toolUse", nil), 103)
	if s.Phase != common.PhaseCallingTools || len(s.PendingToolCalls) != 1 {
		t.Fatalf("phase = %v pending = %d", s.Phase, len(s.PendingToolCalls))
	}
	// A queued steer (or W3's double-fire second line, same shape).
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{
		Text: "排队的话", Kind: common.Steer,
	}}, 104)
	// The late duplicate llm.done: rejected, but wiring still fires turn.end
	// → zombie close + delivery.
	s, cmds := Reduce(s, llmDone([]message.Content{message.TextContent("done")}, "stop", nil), 105)
	// The phase guard rejected the stale response (state unchanged) while
	// wiring still fires turn.end.
	assertCmdNames(t, cmds, "action:turn.end")
	s, _ = Reduce(s, action.TurnEndAction{}, 105)
	// The new turn opened, the half call got its failure result, the steer
	// delivered.
	if s.TurnIndex != 2 {
		t.Fatalf("turn index = %d", s.TurnIndex)
	}
	if len(s.SteerQueue) != 0 {
		t.Fatalf("steer queue = %d", len(s.SteerQueue))
	}
	if s.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.Messages[2].Kind != message.KindToolResult ||
		s.Messages[2].Result.ToolCallID != "c1" || !s.Messages[2].Result.IsError {
		t.Fatalf("repair message = %+v", s.Messages[2])
	}
	if s.Messages[3].Kind != message.KindUser ||
		s.Messages[3].User.Content[0].Text != "排队的话" {
		t.Fatalf("delivered message = %+v", s.Messages[3])
	}
	// The whole loop closed at idle: zero async-safety violations (the
	// P-Idle pairing face included).
	s, _ = Reduce(s, llmDone([]message.Content{message.TextContent("第二答")}, "stop", nil), 106)
	s, _ = Reduce(s, action.TurnEndAction{}, 107)
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if violations := AsyncSafetyViolations(s); len(violations) != 0 {
		t.Fatalf("violations = %v", violations)
	}
}
