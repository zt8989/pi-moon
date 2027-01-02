// Pure-layer loop assertions: what the transition and the wiring each do.
// Ported from core/loop/loop_wbtest.mbt (frozen baseline).
//
// These tests touch no effects — they watch the two TABLES: what an action
// turns the state into, which Cmds it fires. The whole loop is the runtime
// package's black-box tests' job.
package loop

import (
	"fmt"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

func loopTestState() state.AgentState {
	return state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt:   "你是助手",
		ProviderName:   "demo",
		ModelID:        "demo-1",
		ThinkingLevel:  "off",
		ToolNames:      []string{"read"},
		MaxTurns:       nil,
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   120000,
		SessionID:      "s-test",
		Cwd:            "/tmp",
		SessionPath:    "",
	})
}

func loopTestLoaded() state.AgentState {
	s, _ := Reduce(loopTestState(),
		action.PromptInitAction{Data: action.PromptInitData{SystemPrompt: "你是助手"}}, 10)
	s, _ = Reduce(s, action.ModelInitAction{Spec: action.ModelSpec{
		Provider: "demo", ModelID: "demo-1", ThinkingLevel: "off",
		Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
	}}, 11)
	return s
}

func cmdNames(cmds []Cmd) []string {
	var names []string
	for _, cmd := range FlattenCmds(cmds) {
		switch cmd.Kind {
		case CmdRedispatch:
			names = append(names, "action:"+cmd.Action.Name())
		case CmdRunAgent:
			names = append(names, "run-agent")
		case CmdRunTools:
			names = append(names, fmt.Sprintf("run-tools:%d", len(cmd.Calls)))
		case CmdRunCompact:
			names = append(names, "run-compact")
		default:
			names = append(names, "?")
		}
	}
	return names
}

func assertCmdNames(t *testing.T, cmds []Cmd, want ...string) {
	t.Helper()
	got := cmdNames(cmds)
	if len(got) != len(want) {
		t.Fatalf("cmd names = %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("cmd names = %v, want %v", got, want)
		}
	}
}

func user(text string) action.AgentAction {
	return action.UserMessageAction{Input: action.UserInput{Text: text}}
}

func traceKinds(s state.AgentState) []trace.NodeKind {
	var kinds []trace.NodeKind
	for _, id := range s.Trace.Order {
		if node, ok := s.Trace.Nodes[id]; ok {
			kinds = append(kinds, node.Kind)
		}
	}
	return kinds
}

func llmDone(blocks []message.Content, stop string, usage *message.Usage) action.AgentAction {
	return action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content:    blocks,
			StopReason: stop,
			Usage:      usage,
			Timestamp:  0,
		},
	}}
}

func testCall(id string) message.ToolCall {
	return message.ToolCall{ID: id, Name: "read", Arguments: `{"path":"a.txt"}`}
}

func testUsage(input, cacheRead, output, reasoning int64, cost float64, total int64) *message.Usage {
	return &message.Usage{
		Input: input, CacheRead: cacheRead, CacheCreation: 0,
		Output: output, Reasoning: reasoning, Total: total, Cost: cost,
	}
}

// user.message fires ONLY turn.start (sending agent.run too would call the
// model twice).
func TestUserMessageFiresOnlyTurnStart(t *testing.T) {
	s := loopTestLoaded()
	next, cmds := Reduce(s, user("查一下"), 100)
	if next.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", next.Phase)
	}
	if len(next.Messages) != 1 {
		t.Fatalf("messages = %d", len(next.Messages))
	}
	if !next.TraceBegun {
		t.Fatal("trace should have begun")
	}
	assertCmdNames(t, cmds, "action:turn.start")
	// Load nodes land before the user node: prompt.base / prompt.tools /
	// model.init.
	got := traceKinds(next)
	want := []trace.NodeKind{trace.KindPromptBase, trace.KindPromptTools, trace.KindModelInit, trace.KindUser}
	if len(got) != len(want) {
		t.Fatalf("trace kinds = %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("trace kinds = %v, want %v", got, want)
		}
	}
}

// turn.start fires step.start + agent.run; step.start opens the container.
func TestTurnStartFiresStepStartAndAgentRun(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("查一下"), 100)
	s, cmds := Reduce(s, action.TurnStartAction{}, 101)
	assertCmdNames(t, cmds, "action:step.start", "action:agent.run")
	if s.TurnIndex != 1 {
		t.Fatalf("turn index = %d", s.TurnIndex)
	}
	if !s.HasOpenTurnNode {
		t.Fatal("turn container should be open")
	}
	s, cmds = Reduce(s, action.StepStartAction{}, 102)
	assertCmdNames(t, cmds)
	if s.StepIndex != 1 {
		t.Fatalf("step index = %d", s.StepIndex)
	}
	if !s.HasOpenStepNode || !s.HasOpenLlmNode {
		t.Fatal("step container should be open")
	}
	// The step container hangs under the turn container.
	step, ok := s.Trace.Nodes[s.OpenStepNodeID]
	if !ok {
		t.Fatal("step node missing")
	}
	if step.ParentID != s.OpenTurnNodeID {
		t.Fatalf("step parent = %q, want turn %q", step.ParentID, s.OpenTurnNodeID)
	}
}

// With tools: llm.done fires RunTools, the step stays open.
func TestLlmDoneWithToolsRunsTools(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, cmds := Reduce(s, llmDone([]message.Content{
		message.TextContent("我看一下"),
		message.ToolCallContent(testCall("call_1")),
	}, "toolUse", nil), 105)
	if s.Phase != common.PhaseCallingTools {
		t.Fatalf("phase = %v", s.Phase)
	}
	if !s.HasOpenStepNode {
		t.Fatal("step should stay open")
	}
	if len(s.PendingToolCalls) != 1 {
		t.Fatalf("pending = %d", len(s.PendingToolCalls))
	}
	assertCmdNames(t, cmds, "run-tools:1")
}

// No tools: llm.done closes the step, phase back to idle, wiring fires
// turn.end.
func TestLlmDoneWithoutToolsClosesStep(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("说句话"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, cmds := Reduce(s, llmDone([]message.Content{message.TextContent("说完了")}, "stop", nil), 105)
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.HasOpenStepNode {
		t.Fatal("step should be closed")
	}
	if s.StopReason == nil || *s.StopReason != common.StopCompleted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	if s.Turns != 1 {
		t.Fatalf("turns = %d", s.Turns)
	}
	assertCmdNames(t, cmds, "action:turn.end")
	s, _ = Reduce(s, action.TurnEndAction{}, 106)
	if s.HasOpenTurnNode {
		t.Fatal("turn should be closed")
	}
	if s.TurnSteps != 1 {
		t.Fatalf("turn steps = %d", s.TurnSteps)
	}
}

// Timeout retry: the container does not reopen; only the second failure ends
// the turn.
func TestTimeoutRetryKeepsSameContainer(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	stepID := s.OpenStepNodeID
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, cmds := Reduce(s, action.LlmFailedAction{Data: action.LlmFailedData{
		Error: "request timeout", Kind: common.KindTimeout,
	}}, 104)
	// Retrying inside the SAME container.
	if !s.HasOpenStepNode || s.OpenStepNodeID != stepID {
		t.Fatal("retry should keep the same step container")
	}
	if s.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", s.Phase)
	}
	if !s.Retrying {
		t.Fatal("should be retrying")
	}
	if s.LlmAttempts != 2 {
		t.Fatalf("attempts = %d", s.LlmAttempts)
	}
	assertCmdNames(t, cmds, "action:agent.run")
	// Second failure = budget spent.
	s, _ = Reduce(s, action.AgentRunAction{}, 105)
	s, cmds = Reduce(s, action.LlmFailedAction{Data: action.LlmFailedData{
		Error: "request timeout", Kind: common.KindTimeout,
	}}, 106)
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopErrored {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	if s.StopCause == nil || *s.StopCause != common.CauseTimeout {
		t.Fatalf("stop cause = %v", s.StopCause)
	}
	if s.HasOpenStepNode {
		t.Fatal("step should be closed")
	}
	if !s.HasOpenTurnNode {
		t.Fatal("turn should still be open (turn.end comes next)")
	}
	assertCmdNames(t, cmds, "action:turn.end")
	// Two error children + one step.end inside the same step container.
	var errors int
	for _, node := range trace.ChildrenOf(s.Trace, stepID) {
		if node.Kind == trace.KindError {
			errors++
		}
	}
	if errors != 2 {
		t.Fatalf("error children = %d", errors)
	}
}

// session.restored loads messages / trace / cursor back in one action
// without replaying history.
func TestSessionRestoredLoadsAtomically(t *testing.T) {
	withHistory, _ := Reduce(loopTestLoaded(), user("第一句"), 100)
	messages := withHistory.Messages
	history := withHistory.Trace
	tip := history.TipID
	readTool := action.PromptToolDefinition{Name: "read", Description: "读", Parameters: `{"type":"object"}`}
	grepTool := action.PromptToolDefinition{Name: "grep", Description: "搜", Parameters: `{"type":"object"}`}
	restored := action.SessionRestoredAction{Data: action.SessionRestoredData{
		Prompt: action.PromptInitData{SystemPrompt: "恢复出来的 prompt", Tools: []action.PromptToolDefinition{readTool}},
		Tools:  []action.PromptToolDefinition{readTool, grepTool},
		Model: action.ModelSpec{
			Provider: "other", ModelID: "other-1", ThinkingLevel: "low",
			Reasoning: true, Capabilities: action.NoCapabilities, ContextWindow: 2000,
		},
		Messages:     messages,
		Trace:        history,
		PersistedSeq: 42,
		Usage:        message.ZeroUsage(),
	}}
	next, cmds := Reduce(loopTestState(), restored, 200)
	assertCmdNames(t, cmds)
	if next.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", next.Phase)
	}
	if len(next.Messages) != len(messages) {
		t.Fatalf("messages = %d, want %d", len(next.Messages), len(messages))
	}
	if len(next.Trace.Order) != len(history.Order) || next.Trace.TipID != tip {
		t.Fatalf("trace mismatch: tip %q want %q", next.Trace.TipID, tip)
	}
	if !next.TraceBegun {
		t.Fatal("trace should be marked begun")
	}
	if next.Prompt.SystemPrompt != "恢复出来的 prompt" || !next.Prompt.Seeded {
		t.Fatalf("prompt = %+v", next.Prompt)
	}
	// head is the load-time batch; current + declared are the restored batch.
	if !next.Prompt.HasHeadTools || len(next.Prompt.HeadTools) != 1 || next.Prompt.HeadTools[0] != readTool {
		t.Fatalf("head tools = %+v", next.Prompt.HeadTools)
	}
	if len(next.Prompt.Tools) != 2 || len(next.Prompt.DeclaredTools) != 2 {
		t.Fatalf("tools/declared = %d/%d", len(next.Prompt.Tools), len(next.Prompt.DeclaredTools))
	}
	if joinNames(next.ToolNames) != "read,grep" {
		t.Fatalf("tool names = %v", next.ToolNames)
	}
	if next.Model.Provider != "other" || next.Model.ThinkingLevel != "low" {
		t.Fatalf("model = %+v", next.Model)
	}
	if next.ProviderName != "other" || next.ThinkingLevel != "low" {
		t.Fatal("flat aliases not updated")
	}
	if next.PersistedSeq != 42 {
		t.Fatalf("persisted seq = %d", next.PersistedSeq)
	}
	// The next user line appends to the history instead of starting fresh.
	after, _ := Reduce(next, user("第二句"), 300)
	if len(after.Messages) != len(messages)+1 {
		t.Fatalf("messages = %d", len(after.Messages))
	}
	if len(after.Trace.Order) != len(history.Order)+1 {
		t.Fatalf("trace order = %d", len(after.Trace.Order))
	}
}

func joinNames(names []string) string {
	out := ""
	for i, n := range names {
		if i > 0 {
			out += ","
		}
		out += n
	}
	return out
}

// tools.changed only swaps the current set; the next agent.run appends the
// declaration message exactly once.
func TestToolsChangedDeclaresOnce(t *testing.T) {
	readTool := action.PromptToolDefinition{Name: "read", Description: "读", Parameters: `{"type":"object"}`}
	grepTool := action.PromptToolDefinition{Name: "grep", Description: "搜", Parameters: `{"type":"object"}`}
	s, _ := Reduce(loopTestState(),
		action.PromptInitAction{Data: action.PromptInitData{SystemPrompt: "你是助手", Tools: []action.PromptToolDefinition{readTool}}}, 10)
	s, _ = Reduce(s, action.ModelInitAction{Spec: action.ModelSpec{
		Provider: "demo", ModelID: "demo-1", ThinkingLevel: "off",
		Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
	}}, 11)
	s, _ = Reduce(s, user("第一句"), 12)
	changed, cmds := Reduce(s, action.ToolsChangedAction{Tools: []action.PromptToolDefinition{readTool, grepTool}}, 13)
	assertCmdNames(t, cmds)
	if len(changed.Prompt.Tools) != 2 {
		t.Fatalf("tools = %d", len(changed.Prompt.Tools))
	}
	if !changed.Prompt.HasHeadTools || len(changed.Prompt.HeadTools) != 1 {
		t.Fatal("head should keep the loaded batch")
	}
	// Not declared yet: declared is still the head batch.
	if len(changed.Prompt.DeclaredTools) != 1 {
		t.Fatalf("declared = %d", len(changed.Prompt.DeclaredTools))
	}
	if joinNames(changed.ToolNames) != "read,grep" {
		t.Fatalf("tool names = %v", changed.ToolNames)
	}
	// The request is about to go out: one system message appended, declared
	// updated. StepStart first — the real flow opens the step container
	// before AgentRun hits the re-entry branch.
	stepped, _ := Reduce(changed, action.StepStartAction{}, 14)
	running, _ := Reduce(stepped, action.AgentRunAction{}, 15)
	if len(running.Messages) != len(changed.Messages)+1 {
		t.Fatalf("messages = %d, want %d", len(running.Messages), len(changed.Messages)+1)
	}
	last := running.Messages[len(running.Messages)-1]
	if last.Kind != message.KindSystem {
		t.Fatalf("last message kind = %v", last.Kind)
	}
	if !last.System.HasSource || last.System.Source != "tools.changed" {
		t.Fatalf("source = %+v", last.System.Source)
	}
	if !contains(last.System.Content, "added:") || !contains(last.System.Content, "grep") {
		t.Fatalf("content = %q", last.System.Content)
	}
	if len(running.Prompt.DeclaredTools) != 2 {
		t.Fatalf("declared = %d", len(running.Prompt.DeclaredTools))
	}
	// The second agent.run (retry / next step) does not append again.
	again, _ := Reduce(running, action.AgentRunAction{}, 16)
	if len(again.Messages) != len(running.Messages) {
		t.Fatalf("messages = %d, want %d", len(again.Messages), len(running.Messages))
	}
}

// tools.changed: a same-name definition change → updated, and the head stays.
func TestToolsChangedUpdatedKeepsHead(t *testing.T) {
	readV1 := action.PromptToolDefinition{Name: "read", Description: "读 v1", Parameters: `{"type":"object"}`}
	readV2 := action.PromptToolDefinition{Name: "read", Description: "读 v2", Parameters: `{"type":"object","required":["path"]}`}
	s, _ := Reduce(loopTestState(),
		action.PromptInitAction{Data: action.PromptInitData{SystemPrompt: "你是助手", Tools: []action.PromptToolDefinition{readV1}}}, 10)
	s, _ = Reduce(s, user("第一句"), 12)
	changed, _ := Reduce(s, action.ToolsChangedAction{Tools: []action.PromptToolDefinition{readV2}}, 13)
	if !changed.Prompt.HasHeadTools || changed.Prompt.HeadTools[0] != readV1 {
		t.Fatal("head must not move")
	}
	stepped, _ := Reduce(changed, action.StepStartAction{}, 13)
	running, _ := Reduce(stepped, action.AgentRunAction{}, 14)
	last := running.Messages[len(running.Messages)-1]
	if last.Kind != message.KindSystem || !contains(last.System.Content, "updated: read") {
		t.Fatalf("content = %q", last.System.Content)
	}
}

func contains(s, sub string) bool {
	return len(sub) == 0 || indexOf(s, sub) >= 0
}

func indexOf(s, sub string) int {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return i
		}
	}
	return -1
}

// ─── compaction ─────────────────────────────────────────────────────────────

func compactHistory() []message.Message {
	return []message.Message{
		message.UserTextMessage("第一问", 1),
		message.AssistantTextMessage("第一答", "stop", 2),
		message.UserTextMessage("第二问", 3),
		message.AssistantTextMessage("第二答", "stop", 4),
	}
}

// Load history and push keepRecent to 1 — the test wants the cut point to be
// RIGHT, not "is the default-parameter history long enough".
func compactReady() state.AgentState {
	loaded := loopTestLoaded()
	loaded.Messages = compactHistory()
	s, _ := Reduce(loaded, action.CompactSettingsChangedAction{Settings: compact.Settings{
		Enabled: true, ReserveTokens: 200, KeepRecentTokens: 1,
	}}, 20)
	return s
}

func TestCompactRequestPlansAndFiresRunCompact(t *testing.T) {
	s := compactReady()
	next, cmds := Reduce(s, action.CompactRequestAction{Reason: compact.ReasonManual}, 21)
	if !next.Compacting || !next.CompactRequested {
		t.Fatal("compaction should be requested")
	}
	if next.CompactReason == nil || *next.CompactReason != compact.ReasonManual {
		t.Fatalf("reason = %v", next.CompactReason)
	}
	if next.CompactPlan == nil {
		t.Fatal("plan should be precomputed")
	}
	assertCmdNames(t, cmds, "run-compact")
	// The pending node is already open: dying mid-compaction still shows
	// "compaction began".
	node, ok := next.Trace.Nodes[next.OpenCompactNodeID]
	if !ok {
		t.Fatal("compact node missing")
	}
	if node.Kind != trace.KindCompact || node.Status != trace.StatusPending {
		t.Fatalf("node = %v/%v", node.Kind, node.Status)
	}
}

func TestCompactRequestRejectedWhileRunning(t *testing.T) {
	s := compactReady()
	running, _ := Reduce(s, user("再说一句"), 22)
	next, cmds := Reduce(running, action.CompactRequestAction{Reason: compact.ReasonThreshold}, 23)
	if next.Compacting || next.CompactRequested {
		t.Fatal("guards should reject")
	}
	assertCmdNames(t, cmds)
}

func TestCompactRequestRejectedWhileCompacting(t *testing.T) {
	s := compactReady()
	running, _ := Reduce(s, action.CompactRequestAction{Reason: compact.ReasonManual}, 21)
	next, cmds := Reduce(running, action.CompactRequestAction{Reason: compact.ReasonManual}, 22)
	if !next.Compacting {
		t.Fatal("still compacting")
	}
	if next.CompactRequested {
		t.Fatal("second request must not be marked accepted")
	}
	assertCmdNames(t, cmds)
}

func TestCompactDoneSwapsHistoryAndClosesNode(t *testing.T) {
	s := compactReady()
	running, _ := Reduce(s, action.CompactRequestAction{Reason: compact.ReasonManual}, 21)
	nodeID := running.OpenCompactNodeID
	summary := compact.BuildSummaryMessage("压缩后的摘要", 100, 22)
	next, cmds := Reduce(running, action.CompactDoneAction{Data: action.CompactDoneData{
		Messages:        []message.Message{summary},
		Summary:         "压缩后的摘要",
		TokensBefore:    100,
		SummarizedCount: 3,
		KeptCount:       1,
		Usage:           testUsage(10, 0, 5, 0, 0.5, 15),
	}}, 22)
	assertCmdNames(t, cmds)
	if next.Compacting {
		t.Fatal("compaction should be done")
	}
	if len(next.Messages) != 1 || !compact.IsSummaryMessage(next.Messages[0]) {
		t.Fatal("history should be the summary")
	}
	// The compact node advanced the tip: post-compaction history grows from
	// the summary.
	if next.Trace.TipID != nodeID {
		t.Fatalf("tip = %q, want %q", next.Trace.TipID, nodeID)
	}
	node := next.Trace.Nodes[nodeID]
	if node.Status != trace.StatusOk || !contains(node.Label, "3 条 → 1 条") {
		t.Fatalf("node = %+v", node)
	}
	if next.LastCompaction == nil || next.LastCompaction.Reason != compact.ReasonManual {
		t.Fatalf("last compaction = %+v", next.LastCompaction)
	}
	if next.CompactionEpoch != 1 {
		t.Fatalf("epoch = %d", next.CompactionEpoch)
	}
	// The summary call's usage lands in both the session total and the last
	// step.
	if next.SessionUsage.Total != 15 {
		t.Fatalf("session usage total = %d", next.SessionUsage.Total)
	}
	if next.Usage == nil || next.Usage.Total != 15 {
		t.Fatalf("usage = %+v", next.Usage)
	}
	if next.LastCompaction.Usage == nil || next.LastCompaction.Usage.Total != 15 {
		t.Fatalf("compaction usage = %+v", next.LastCompaction.Usage)
	}
	// Compaction never changes "why the last round stopped".
	if next.StopCause != nil {
		t.Fatalf("stop cause = %v", next.StopCause)
	}
}

// ─── session_usage accumulation (#77) ───────────────────────────────────────

// llmDoneUsage builds an LlmDone whose usage has every component set.
func llmDoneUsage(input, cacheRead, output, reasoning int64, cost float64, stop string, timestamp int64) action.AgentAction {
	return action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content:    []message.Content{message.TextContent("答")},
			StopReason: stop,
			Usage:      testUsage(input, cacheRead, output, reasoning, cost, input+cacheRead+output),
			Timestamp:  timestamp,
		},
	}}
}

// Two LlmDones: session_usage adds every component; usage is the last step
// (T-L1).
func TestSessionUsageAddsAllComponents(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	// First step: with tools → calling-tools.
	s, _ = Reduce(s, action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content: []message.Content{
				message.TextContent("看一下"),
				message.ToolCallContent(testCall("call_1")),
			},
			StopReason: "toolUse",
			Usage:      testUsage(10, 0, 5, 1, 0.5, 15),
			Timestamp:  104,
		},
	}}, 105)
	if s.Phase != common.PhaseCallingTools {
		t.Fatalf("phase = %v", s.Phase)
	}
	// The batch closes back to thinking; the second LlmDone (§1.4's
	// 7451 in (+7296 cache)).
	s, _ = Reduce(s, action.ToolResultAction{Result: message.ToolResultPart{
		ToolCallID: "call_1", ToolName: "read",
		Content: []message.Content{message.TextContent("内容")},
	}}, 107)
	s, _ = Reduce(s, action.ToolBatchDoneAction{Count: 1}, 108)
	s, _ = Reduce(s, action.AgentRunAction{}, 109)
	s, _ = Reduce(s, llmDoneUsage(104, 7296, 23, 2, 0.001, "stop", 110), 111)
	// Totals = 10+104 / 0+7296 / 5+23 / 1+2 / 15+7423 / 0.5+0.001.
	if s.SessionUsage.Input != 114 || s.SessionUsage.CacheRead != 7296 ||
		s.SessionUsage.Output != 28 || s.SessionUsage.Reasoning != 3 ||
		s.SessionUsage.Total != 7438 {
		t.Fatalf("session usage = %+v", s.SessionUsage)
	}
	if s.SessionUsage.Cost < 0.5009 || s.SessionUsage.Cost > 0.5011 {
		t.Fatalf("cost = %v", s.SessionUsage.Cost)
	}
	// Last step = the second call's usage.
	if s.Usage == nil || s.Usage.Input != 104 || s.Usage.CacheRead != 7296 || s.Usage.Output != 23 {
		t.Fatalf("usage = %+v", s.Usage)
	}
}

// session_usage: restore brings history back, later LlmDones add on top
// (T-L3).
func TestSessionUsageRestoresAndAccumulates(t *testing.T) {
	s := loopTestState()
	messages := []message.Message{message.UserTextMessage("旧", 1)}
	s, _ = Reduce(s, action.SessionRestoredAction{Data: action.SessionRestoredData{
		Prompt: action.PromptInitData{SystemPrompt: "你是助手"},
		Model: action.ModelSpec{
			Provider: "demo", ModelID: "demo-1", ThinkingLevel: "off",
			Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
		},
		Messages:     messages,
		Trace:        s.Trace,
		PersistedSeq: 0,
		Usage:        message.Usage{Input: 1000, CacheRead: 200, Output: 100, Reasoning: 10, Total: 1300, Cost: 0.3},
	}}, 100)
	// After restore the total is the file's value; the last step is still nil
	// (this process hasn't called the model).
	if s.SessionUsage.Input != 1000 || s.SessionUsage.Cost < 0.299 || s.SessionUsage.Cost > 0.301 {
		t.Fatalf("session usage = %+v", s.SessionUsage)
	}
	if s.Usage != nil {
		t.Fatal("usage should be nil after restore")
	}
	// Run one more: adds on top of the history.
	s, _ = Reduce(s, user("新话"), 101)
	s, _ = Reduce(s, action.TurnStartAction{}, 102)
	s, _ = Reduce(s, action.StepStartAction{}, 103)
	s, _ = Reduce(s, action.AgentRunAction{}, 104)
	s, _ = Reduce(s, llmDoneUsage(10, 0, 5, 0, 0.01, "stop", 105), 106)
	if s.SessionUsage.Input != 1010 || s.SessionUsage.Output != 105 {
		t.Fatalf("session usage = %+v", s.SessionUsage)
	}
	if s.SessionUsage.Cost < 0.309 || s.SessionUsage.Cost > 0.311 {
		t.Fatalf("cost = %v", s.SessionUsage.Cost)
	}
}

// session_usage: ConversationReset zeroes it (T-L4).
func TestSessionUsageResetsOnConversationReset(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, llmDoneUsage(10, 0, 5, 0, 0.5, "stop", 104), 105)
	if s.SessionUsage.Input != 10 {
		t.Fatalf("session usage = %+v", s.SessionUsage)
	}
	reset, _ := Reduce(s, action.ConversationResetAction{}, 106)
	if !reset.SessionUsage.IsZero() {
		t.Fatalf("session usage = %+v", reset.SessionUsage)
	}
	if reset.Usage != nil {
		t.Fatal("usage should be nil")
	}
}

// session_usage: aborted usage still accumulates, last_context_tokens skips
// it (T-L5).
func TestSessionUsageAbortedAccumulatesButSkipsContext(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, llmDoneUsage(500, 0, 50, 0, 0.4, "aborted", 104), 105)
	// The upstream already billed those tokens: aborted joins the total.
	if s.SessionUsage.Input != 500 || s.SessionUsage.Output != 50 {
		t.Fatalf("session usage = %+v", s.SessionUsage)
	}
	// The compaction threshold unchanged: the aborted round is not context.
	if _, ok := compact.LastContextTokens(s.Messages); ok {
		t.Fatal("aborted round must not count as context")
	}
}

// session_usage: a late LlmDone in calling-tools phase books nothing (T-L6).
func TestSessionUsageLateLlmDoneRejected(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	s, _ = Reduce(s, action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content:    []message.Content{message.ToolCallContent(testCall("call_1"))},
			StopReason: "toolUse",
			Usage:      testUsage(10, 0, 5, 0, 0.5, 15),
			Timestamp:  104,
		},
	}}, 105)
	if s.Phase != common.PhaseCallingTools {
		t.Fatalf("phase = %v", s.Phase)
	}
	// Stale done (late after abort / replayed old response): the phase guard
	// drops the whole action, nothing books.
	next, _ := Reduce(s, llmDoneUsage(999, 0, 999, 0, 9.9, "stop", 106), 107)
	if next.SessionUsage.Input != 10 || next.SessionUsage.Output != 5 {
		t.Fatalf("session usage = %+v", next.SessionUsage)
	}
	if next.SessionUsage.Cost < 0.499 || next.SessionUsage.Cost > 0.501 {
		t.Fatalf("cost = %v", next.SessionUsage.Cost)
	}
	if next.Phase != common.PhaseCallingTools {
		t.Fatalf("phase = %v", next.Phase)
	}
}

func TestCompactFailedKeepsConversation(t *testing.T) {
	s := compactReady()
	running, _ := Reduce(s, action.CompactRequestAction{Reason: compact.ReasonManual}, 21)
	before := append([]message.Message(nil), running.Messages...)
	nodeID := running.OpenCompactNodeID
	next, _ := Reduce(running, action.CompactFailedAction{Data: action.CompactFailedData{
		Error: "摘要被 token 上限截断",
	}}, 22)
	if next.Compacting {
		t.Fatal("compaction should have ended")
	}
	if len(next.Messages) != len(before) || next.Messages[0].Text() != before[0].Text() {
		t.Fatal("conversation must stay untouched")
	}
	if next.StopCause == nil || *next.StopCause != common.CauseCompactError {
		t.Fatalf("stop cause = %v", next.StopCause)
	}
	if !next.HasError || !contains(next.Error, "截断") {
		t.Fatalf("error = %q", next.Error)
	}
	node := next.Trace.Nodes[nodeID]
	if node.Status != trace.StatusErrored {
		t.Fatalf("node status = %v", node.Status)
	}
	// The failure node hangs under the compact node: the tree shows WHICH
	// step failed.
	errorNode := next.Trace.Nodes[next.ErrorNodeID]
	if errorNode.ParentID != nodeID || errorNode.Kind != trace.KindError {
		t.Fatalf("error node = %+v", errorNode)
	}
}

// When there is nothing to compact, answer with a "0 → N" done instead of
// staying silent.
func TestCompactRequestNothingToCompact(t *testing.T) {
	s := loopTestLoaded()
	s.Messages = []message.Message{message.UserTextMessage("只有一问", 1)}
	running, cmds := Reduce(s, action.CompactRequestAction{Reason: compact.ReasonManual}, 21)
	if !running.Compacting {
		t.Fatal("compaction should start")
	}
	assertCmdNames(t, cmds, "action:compact.done")
	next, _ := Reduce(running, action.CompactDoneAction{Data: action.CompactDoneData{
		Messages:        running.Messages,
		Summary:         "",
		TokensBefore:    0,
		SummarizedCount: 0,
		KeptCount:       len(running.Messages),
	}}, 22)
	if next.Compacting {
		t.Fatal("compaction should be done")
	}
	if len(next.Messages) != 1 {
		t.Fatalf("messages = %d", len(next.Messages))
	}
	if next.LastCompaction == nil || next.LastCompaction.SummarizedCount != 0 {
		t.Fatalf("last compaction = %+v", next.LastCompaction)
	}
	// History unchanged, epoch untouched (the persister must not rewrite).
	if next.CompactionEpoch != 0 {
		t.Fatalf("epoch = %d", next.CompactionEpoch)
	}
	lastNode := next.Trace.Nodes[next.Trace.Order[len(next.Trace.Order)-1]]
	if !contains(lastNode.Label, "没什么可压") {
		t.Fatalf("label = %q", lastNode.Label)
	}
}

// decide_compaction: manual ignores enabled; threshold reads occupancy;
// overflow reads the error text.
func TestDecideCompaction(t *testing.T) {
	s := compactReady()
	// Auto off: manual still compacts.
	disabled := s
	disabled.CompactSettings = compact.Settings{Enabled: false, ReserveTokens: 200, KeepRecentTokens: 1}
	manual := DecideCompaction(disabled, true)
	if !manual.Should || manual.Reason == nil || *manual.Reason != compact.ReasonManual {
		t.Fatalf("manual = %+v", manual)
	}
	if DecideCompaction(disabled, false).Should {
		t.Fatal("automatic must be off when disabled")
	}
	// Threshold: window 1000, reserve clamped to 200 → past 800 it's time.
	assistant := message.AssistantMsg(&message.AssistantPart{
		Content:    []message.Content{message.TextContent("答")},
		StopReason: "stop",
		Usage:      testUsage(600, 0, 300, 0, 0, 900),
	})
	filled := s
	filled.Messages = []message.Message{message.UserTextMessage("问", 0), assistant}
	threshold := DecideCompaction(filled, false)
	if !threshold.Should || threshold.Reason == nil || *threshold.Reason != compact.ReasonThreshold {
		t.Fatalf("threshold = %+v", threshold)
	}
	if !threshold.HasContext || threshold.ContextTokens != 900 {
		t.Fatalf("context = %d/%v", threshold.ContextTokens, threshold.HasContext)
	}
	// Overflow: the provider's wording alone decides (no need to wait for
	// usage to give it away).
	overflowed := s
	overflowed.Error = "This model's maximum context length is 4096 tokens"
	overflowed.HasError = true
	overflow := DecideCompaction(overflowed, false)
	if !overflow.Should || overflow.Reason == nil || *overflow.Reason != compact.ReasonOverflow {
		t.Fatalf("overflow = %+v", overflow)
	}
}
