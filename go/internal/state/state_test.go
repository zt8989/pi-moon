// state 构造与快照断言：初始字段、Clone 深拷贝（旧状态不被后续转移污染 —
// 模型检查与 effect 快照依赖它）。
package state

import (
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

func TestCreateInitialState(t *testing.T) {
	cap := 25
	s := CreateInitialState(InitialStateOptions{
		SystemPrompt:   "p",
		ProviderName:   "prov",
		ModelID:        "m",
		ThinkingLevel:  "off",
		ToolNames:      []string{"read"},
		MaxTurns:       &cap,
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   120000,
		SessionID:      "sid",
		Cwd:            "/tmp",
		SessionPath:    "/tmp/s.jsonl",
	})
	if s.Phase != common.PhaseIdle || s.TraceBegun || s.Compacting {
		t.Fatalf("initial = %+v", s)
	}
	if s.SessionID != "sid" || s.Cwd != "/tmp" || s.SessionPath != "/tmp/s.jsonl" {
		t.Fatal("identity fields")
	}
	if s.Model.ContextWindow != 0 || s.Model.Reasoning {
		t.Fatal("model conservative before load")
	}
	if !s.SessionUsage.IsZero() || s.Usage != nil {
		t.Fatal("usage starts clean")
	}
	if s.CompactSettings != compact.DefaultSettings() {
		t.Fatalf("compact settings = %+v", s.CompactSettings)
	}
	if s.MaxTurns == nil || *s.MaxTurns != 25 || s.MaxLlmAttempts != 2 || s.LlmTimeoutMs != DefaultLlmTimeoutMs {
		t.Fatal("budget fields")
	}
	if s.Ui.Page != action.UiChat {
		t.Fatal("ui default")
	}
}

// Clone returns an isolated snapshot: mutating the clone's slices / maps /
// trace never reaches the original (the model checker holds old states).
func TestCloneIsolation(t *testing.T) {
	s := CreateInitialState(DefaultOptions("sid", "/tmp"))
	s.Messages = append(s.Messages, message.UserTextMessage("一", 1))
	s.Prompt.Tools = []action.PromptToolDefinition{{Name: "read"}}
	s.OpenToolNodeIDs = map[string]string{"c1": "n1"}
	s.ToolTimings = map[string]int64{"c1": 5}
	s.Trace, _ = trace.Append(s.Trace, "", trace.KindUser, trace.StatusOk, "x", 1)

	c := s.Clone()
	c.Messages[0] = message.UserTextMessage("改", 2)
	c.Prompt.Tools[0] = action.PromptToolDefinition{Name: "改"}
	c.OpenToolNodeIDs["c2"] = "n2"
	delete(c.ToolTimings, "c1")
	c.Trace, _ = trace.Append(c.Trace, "", trace.KindUser, trace.StatusOk, "y", 2)

	if s.Messages[0].Text() != "一" {
		t.Fatal("messages leaked")
	}
	if s.Prompt.Tools[0].Name != "read" {
		t.Fatal("prompt tools leaked")
	}
	if _, ok := s.OpenToolNodeIDs["c2"]; ok {
		t.Fatal("open tool ids leaked")
	}
	if _, ok := s.ToolTimings["c1"]; !ok {
		t.Fatal("tool timings leaked")
	}
	if len(s.Trace.Order) != 1 {
		t.Fatalf("trace leaked: %d nodes", len(s.Trace.Order))
	}
}
