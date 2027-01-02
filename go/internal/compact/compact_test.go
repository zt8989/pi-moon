// The pure compaction policy: estimation, clamping, cut points, summary
// markers. Ported from core/compact/compact_wbtest.mbt (frozen baseline).
package compact

import (
	"strings"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/message"
)

func longText(count int) string { return strings.Repeat("x", count) }

func textMessage(text string) message.Message { return message.UserTextMessage(text, 0) }

func assistantText(text string) message.Message {
	return message.AssistantTextMessage(text, "stop", 0)
}

func assistantWithCall(name, arguments string) message.Message {
	return message.AssistantMsg(&message.AssistantPart{
		Content: []message.Content{
			message.TextContent("调用工具"),
			message.ToolCallContent(message.ToolCall{ID: "call_1", Name: name, Arguments: arguments}),
		},
		StopReason: "toolUse",
	})
}

func resultMessage(text string) message.Message {
	return message.ToolResultTextMessage(
		message.ToolCall{ID: "call_1", Name: "read", Arguments: "{}"},
		text, false, 0)
}

func TestEstimateTokens(t *testing.T) {
	if got := EstimateTokens(textMessage("12345678")); got != 2 {
		t.Fatalf("estimate = %d", got)
	}
	if got := EstimateTokens(textMessage("123456789")); got != 3 {
		t.Fatalf("estimate = %d", got)
	}
	if got := EstimateTokens(resultMessage("12345678")); got != 2 {
		t.Fatalf("estimate = %d", got)
	}
	// Tool calls count the name and the arguments.
	if got := EstimateTokens(assistantWithCall("read", "{}")); got <= 0 {
		t.Fatalf("estimate = %d", got)
	}
}

func TestEffectiveSettingsClamps(t *testing.T) {
	clamped := EffectiveSettings(DefaultSettings(), 1000)
	if clamped.ReserveTokens != 200 || clamped.KeepRecentTokens != 500 {
		t.Fatalf("clamped = %+v", clamped)
	}
	// Window unknown (0): no clamping.
	unknown := EffectiveSettings(DefaultSettings(), 0)
	if unknown.ReserveTokens != 16384 || unknown.KeepRecentTokens != 20000 {
		t.Fatalf("unknown = %+v", unknown)
	}
}

// plan_cut never cuts on a toolResult: when the budget runs out on one, the
// cut falls back to the user line after it.
func TestPlanCutSkipsToolResult(t *testing.T) {
	messages := []message.Message{
		textMessage("第一问"),
		assistantWithCall("read", `{"path":"a.txt"}`),
		resultMessage(longText(4000)),
		textMessage("第二问"),
		assistantText("第二答"),
	}
	plan := PlanCut(messages, 15)
	if plan == nil {
		t.Fatal("plan should exist")
	}
	if plan.IsSplitTurn {
		t.Fatal("cut should not be mid-turn")
	}
	if len(plan.Kept) != 2 || plan.Kept[0].Kind != message.KindUser {
		t.Fatalf("kept = %v", plan.Kept)
	}
	if len(plan.Summarized) != 3 {
		t.Fatalf("summarized = %d", len(plan.Summarized))
	}
	if plan.TokensBefore != EstimateMessagesTokens(messages) {
		t.Fatalf("tokens before = %d", plan.TokensBefore)
	}
}

// A cut landing mid-turn yields a turn_prefix instead of dropping half a
// turn's context.
func TestPlanCutSplitTurn(t *testing.T) {
	messages := []message.Message{
		textMessage("第一问"),
		assistantText("第一答"),
		textMessage("第二问"),
		assistantText("第二答"),
	}
	// The budget covers only the last cell → the cut lands on the assistant,
	// walking back to its user (第二问).
	plan := PlanCut(messages, 1)
	if plan == nil {
		t.Fatal("plan should exist")
	}
	if !plan.IsSplitTurn {
		t.Fatal("cut should be mid-turn")
	}
	if len(plan.TurnPrefix) != 1 || plan.TurnPrefix[0].Kind != message.KindUser {
		t.Fatalf("turn prefix = %v", plan.TurnPrefix)
	}
	if len(plan.Kept) != 1 || len(plan.Summarized) != 2 {
		t.Fatalf("kept/summarized = %d/%d", len(plan.Kept), len(plan.Summarized))
	}
}

// Nothing to summarize: nil (compacting would change nothing and cost a
// call).
func TestPlanCutNothingToCompact(t *testing.T) {
	if PlanCut([]message.Message{textMessage("只有一句"), assistantText("只有一答")}, 100000) != nil {
		t.Fatal("short history should give nil")
	}
	if PlanCut(nil, 1000) != nil {
		t.Fatal("empty history should give nil")
	}
	// The head is a mid-history system declaration: not "conversation", so
	// no empty summary.
	withSystem := []message.Message{
		message.SystemMsg(&message.SystemPart{
			Role: "system", Content: "[toolset changed] added: grep",
			Source: "tools.changed", HasSource: true,
		}),
		textMessage("问"),
		assistantText("答"),
	}
	if PlanCut(withSystem, 100000) != nil {
		t.Fatal("system head alone must not compact")
	}
}

// The summary message is recognized by the structural marker, not content.
func TestSummaryMessageMarkers(t *testing.T) {
	m := BuildSummaryMessage("这是摘要", 1234, 7)
	if !IsSummaryMessage(m) {
		t.Fatal("summary should be marked")
	}
	if body, ok := SummaryBody(m); !ok || body != "这是摘要" {
		t.Fatalf("body = %q %v", body, ok)
	}
	if m.Kind != message.KindUser || !m.User.CompactionSummary ||
		m.User.TokensBefore != 1234 || m.User.Timestamp != 7 {
		t.Fatalf("part = %+v", m.User)
	}
	// The user typing the exact same text is NOT a summary.
	fake := textMessage("[summary] 这是摘要")
	if IsSummaryMessage(fake) {
		t.Fatal("user text must not be a summary")
	}
}

// last_summary_text takes the tail's latest summary (iterative compaction's
// starting point).
func TestLastSummaryText(t *testing.T) {
	messages := []message.Message{
		textMessage("早先的话"),
		BuildSummaryMessage("上一次的摘要", 100, 0),
		textMessage("后来的话"),
	}
	if text, ok := LastSummaryText(messages); !ok || text != "上一次的摘要" {
		t.Fatalf("last summary = %q %v", text, ok)
	}
	if _, ok := LastSummaryText([]message.Message{textMessage("没有摘要")}); ok {
		t.Fatal("no summary expected")
	}
}

// file_lists extracts paths from read / write / edit arguments.
func TestFileLists(t *testing.T) {
	messages := []message.Message{
		assistantWithCall("read", `{"path":"a.txt"}`),
		assistantWithCall("write", `{"path":"b.txt"}`),
		assistantWithCall("edit", `{"path":"c.txt"}`),
		assistantWithCall("read", `{"path":"c.txt"}`),
	}
	read, modified := FileLists(messages)
	if len(read) != 1 || read[0] != "a.txt" {
		t.Fatalf("read = %v", read)
	}
	if len(modified) != 2 || modified[0] != "b.txt" || modified[1] != "c.txt" {
		t.Fatalf("modified = %v", modified)
	}
}
