// message 模型断言：usage 七分量加减、文本拼装、toolCall/toolResult 配对、
// 构造糖。对照 core/message 语义（冻结基线）。
package message

import "testing"

func TestAddSubUsage(t *testing.T) {
	a := Usage{Input: 100, CacheRead: 200, CacheCreation: 5, Output: 50, Reasoning: 10, Total: 355, Cost: 1.5}
	b := Usage{Input: 10, CacheRead: 20, CacheCreation: 1, Output: 5, Reasoning: 2, Total: 36, Cost: 0.25}
	sum := AddUsage(a, b)
	if sum.Input != 110 || sum.CacheRead != 220 || sum.CacheCreation != 6 ||
		sum.Output != 55 || sum.Reasoning != 12 || sum.Total != 391 {
		t.Fatalf("add = %+v", sum)
	}
	if sum.Cost < 1.749 || sum.Cost > 1.751 {
		t.Fatalf("cost = %v", sum.Cost)
	}
	diff := SubUsage(sum, b)
	if diff != a {
		t.Fatalf("sub = %+v", diff)
	}
	if !ZeroUsage().IsZero() || sum.IsZero() {
		t.Fatal("isZero")
	}
}

func TestContentHelpers(t *testing.T) {
	call := ToolCall{ID: "c1", Name: "read", Arguments: "{}"}
	blocks := []Content{TextContent("你好"), ThinkingContent("想"), ToolCallContent(call), ImageContent("u")}
	if got := ContentsText(blocks); got != "你好 想 [调用 read] [image]" {
		t.Fatalf("contents text = %q", got)
	}
}

func TestMessageAccessors(t *testing.T) {
	call := ToolCall{ID: "c1", Name: "read", Arguments: "{}"}
	msgs := []Message{
		UserTextMessage("问", 1),
		AssistantMsg(&AssistantPart{
			Content:    []Content{TextContent("答"), ToolCallContent(call)},
			StopReason: "toolUse", Timestamp: 2,
		}),
		ToolResultTextMessage(call, "结果", false, 3),
		SystemMsg(&SystemPart{Role: "system", Content: "声明", Timestamp: 4}),
	}
	roles := ""
	for _, m := range msgs {
		roles += m.Role() + ","
	}
	if roles != "user,assistant,toolResult,system," {
		t.Fatalf("roles = %q", roles)
	}
	if msgs[1].Text() != "答 [调用 read]" {
		t.Fatalf("assistant text = %q", msgs[1].Text())
	}
	if msgs[3].Text() != "声明" {
		t.Fatalf("system text = %q", msgs[3].Text())
	}
	calls := msgs[1].ToolCalls()
	if len(calls) != 1 || calls[0].ID != "c1" {
		t.Fatalf("tool calls = %v", calls)
	}
	if len(msgs[0].ToolCalls()) != 0 {
		t.Fatal("user message has no calls")
	}
	if id, ok := msgs[2].ToolResultID(); !ok || id != "c1" {
		t.Fatalf("result id = %q %v", id, ok)
	}
	if _, ok := msgs[0].ToolResultID(); ok {
		t.Fatal("user message has no result id")
	}
	if msgs[0].Timestamp() != 1 || msgs[3].Timestamp() != 4 {
		t.Fatal("timestamps")
	}
}
