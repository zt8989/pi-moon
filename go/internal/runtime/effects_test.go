// Kernel-effect tests: the tool-behavior override chain (the plugin seam),
// the request-assembly seam, and the loop×provider integration — retry owned
// by the reducer (F1: RunChat never enters goai's withRetry path; every
// upstream failure comes home as llm.failed and the reducer decides).
package runtime

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/loop"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/provider"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// callingToolsState walks the pure reducer to the calling-tools phase with
// one pending call (the snapshot runToolsEffect consumes).
func callingToolsState(t *testing.T) state.AgentState {
	t.Helper()
	s := state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt: "你是助手", ProviderName: "fake", ModelID: "fake-1",
		SessionID: "s-eff", Cwd: "/tmp",
	})
	step := func(s state.AgentState, a action.AgentAction) state.AgentState {
		next, _ := loop.Reduce(s, a, 100)
		return next
	}
	s = step(s, action.PromptInitAction{Data: action.PromptInitData{
		SystemPrompt: "你是助手",
		Tools:        []action.PromptToolDefinition{{Name: "read", Description: "读", Parameters: "{}"}},
	}})
	s = step(s, action.UserMessageAction{Input: action.UserInput{Text: "查"}})
	s = step(s, action.TurnStartAction{})
	s = step(s, action.StepStartAction{})
	s = step(s, action.AgentRunAction{})
	s = step(s, action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content: []message.Content{
				message.TextContent("看一下"),
				message.ToolCallContent(message.ToolCall{ID: "c1", Name: "read", Arguments: "{}"}),
			},
			StopReason: "toolUse",
		},
	}})
	if s.Phase != common.PhaseCallingTools {
		t.Fatalf("phase = %v", s.Phase)
	}
	return s
}

// The route chain is the plugin seam: the first route owning a name executes
// it, overriding the fallback executor; unclaimed names land on the fallback;
// with no route and no fallback the call gets the 未知工具 error result.
func TestToolRouteChainOverridesFallback(t *testing.T) {
	s := callingToolsState(t)
	// The batch carries two calls; the snapshot's pending list must carry
	// both (a result for a call outside the pending list is correctly
	// rejected by the reducer as unowned).
	s.PendingToolCalls = []message.ToolCall{
		{ID: "c1", Name: "read", Arguments: "{}"},
		{ID: "c2", Name: "bash", Arguments: "{}"},
	}
	agent := NewAgent(s, NoopEffectTable(), runtimeTestClock())
	d := &Dispatch{agent: agent}
	cfg := KernelConfig{Now: func() int64 { return 100 }}
	cfg.ToolRoutes = []ToolRoute{{
		Owns: func(name string) bool { return name == "read" },
		Run: func(_ context.Context, _ message.ToolCall, _ func([]message.Content)) ToolOutcome {
			return ToolOutcome{Content: []message.Content{message.TextContent("插件覆盖的结果")}}
		},
	}}
	cfg.Tools = func(_ context.Context, call message.ToolCall, _ func([]message.Content)) ToolOutcome {
		return ToolOutcome{Content: []message.Content{message.TextContent("本地回退：" + call.Name)}}
	}
	if err := runToolsEffect(context.Background(), cfg, provider.NoopHooks(), s, []message.ToolCall{
		{ID: "c1", Name: "read", Arguments: "{}"},
		{ID: "c2", Name: "bash", Arguments: "{}"},
	}, d); err != nil {
		t.Fatal(err)
	}
	final := agent.State()
	if len(final.Messages) < 4 {
		t.Fatalf("messages = %d", len(final.Messages))
	}
	// c1 (read): the route wins.
	r1 := final.Messages[len(final.Messages)-2]
	if r1.Kind != message.KindToolResult || message.ContentsText(r1.Result.Content) != "插件覆盖的结果" {
		t.Fatalf("route result = %+v content=%q", r1, message.ContentsText(r1.Result.Content))
	}
	// c2 (bash): unclaimed → fallback.
	r2 := final.Messages[len(final.Messages)-1]
	if r2.Kind != message.KindToolResult || message.ContentsText(r2.Result.Content) != "本地回退：bash" {
		t.Fatalf("fallback result = %+v content=%q", r2, message.ContentsText(r2.Result.Content))
	}
	// Batch closed, phase back to thinking.
	if final.Phase != common.PhaseThinking {
		t.Fatalf("phase = %v", final.Phase)
	}
}

func TestToolRouteMissingFallsToUnknownTool(t *testing.T) {
	s := callingToolsState(t)
	agent := NewAgent(s, NoopEffectTable(), runtimeTestClock())
	d := &Dispatch{agent: agent}
	cfg := KernelConfig{Now: func() int64 { return 100 }}
	if err := runToolsEffect(context.Background(), cfg, provider.NoopHooks(), s, []message.ToolCall{
		{ID: "c1", Name: "bash", Arguments: "{}"},
	}, d); err != nil {
		t.Fatal(err)
	}
	final := agent.State()
	r := final.Messages[len(final.Messages)-1]
	if r.Kind != message.KindToolResult || !r.Result.IsError ||
		!strings.Contains(message.ContentsText(r.Result.Content), "未知工具：bash") {
		t.Fatalf("result = %+v", r)
	}
}

// ─── loop × provider integration ────────────────────────────────────────────

type capturedRequest struct {
	mu     sync.Mutex
	count  int
	bodies []map[string]any
}

func (c *capturedRequest) record(r *http.Request, body []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.count++
	parsed := map[string]any{}
	_ = json.Unmarshal(body, &parsed)
	c.bodies = append(c.bodies, parsed)
}

func (c *capturedRequest) hitCount() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.count
}

func (c *capturedRequest) lastBody() map[string]any {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.bodies[len(c.bodies)-1]
}

func writeKernelTestConfig2(t *testing.T, baseURL string) string {
	t.Helper()
	models := `{"providers":{"test":{"baseUrl":"` + baseURL + `","apiKey":"test-key",` +
		`"api":"openai-completions","models":[{"id":"test-model","name":"Test","reasoning":true,` +
		`"thinkingLevelMap":{"off":null},"compat":{"thinkingFormat":"openai"}}]}}}`
	dir := t.TempDir()
	if err := os.WriteFile(dir+"/models.json", []byte(models), 0o644); err != nil {
		t.Fatal(err)
	}
	return dir
}

// sseOK writes one minimal valid openai-completions stream: a content delta,
// a finish chunk with usage, [DONE].
func sseOK(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("event: chunk\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"好了\"}}]}\n\n" +
		"event: chunk\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":12}}\n\n" +
		"event: chunk\ndata: [DONE]\n\n"))
}

func kernelAgent(t *testing.T, cfg KernelConfig) *Agent {
	t.Helper()
	s := state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt: "你是助手", ProviderName: "test", ModelID: "test-model",
		ToolNames: []string{"read"}, MaxLlmAttempts: 2,
		SessionID: "s-int", Cwd: "/tmp",
	})
	agent := NewAgent(s, KernelEffects(cfg), runtimeTestClock())
	mustSend(t, agent, action.PromptInitAction{Data: action.PromptInitData{
		SystemPrompt: "你是助手",
		Tools:        []action.PromptToolDefinition{{Name: "read", Description: "读", Parameters: "{}"}},
	}})
	mustSend(t, agent, action.ModelInitAction{Spec: action.ModelSpec{
		Provider: "test", ModelID: "test-model", ThinkingLevel: "off",
		Reasoning: true, Capabilities: action.NoCapabilities, ContextWindow: 1000,
	}})
	return agent
}

// F1: retry lives in the reducer only. The upstream fails once (500) and
// succeeds on the second attempt: exactly two upstream hits (no internal
// retry inside RunChat), one error child plus the result inside the SAME
// step container, and the turn completes.
func TestKernelRetryOwnedByReducer(t *testing.T) {
	cap := &capturedRequest{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := readAllBody(r)
		if cap.hitCount() == 0 {
			cap.record(r, body)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = w.Write([]byte(`{"error":{"message":"upstream exploded","type":"server_error"}}`))
			return
		}
		cap.record(r, body)
		sseOK(w)
	}))
	defer srv.Close()
	cfg := provider.LoadPiConfigWithEnv(writeKernelTestConfig2(t, srv.URL), map[string]string{})
	resolved, err := cfg.Resolve("test", "test-model", "", "")
	if err != nil {
		t.Fatal(err)
	}
	agent := kernelAgent(t, KernelConfig{
		Client:  provider.NewClient(resolved),
		Options: provider.ChatOptionsDefaults(),
	})
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查"}})
	s := agent.State()
	if cap.hitCount() != 2 {
		t.Fatalf("upstream hits = %d, want 2 (kernel retried, provider must not)", cap.hitCount())
	}
	if s.Phase != common.PhaseIdle {
		t.Fatalf("phase = %v", s.Phase)
	}
	if s.StopReason == nil || *s.StopReason != common.StopCompleted {
		t.Fatalf("stop reason = %v", s.StopReason)
	}
	if len(s.Messages) != 2 {
		t.Fatalf("messages = %d", len(s.Messages))
	}
	if s.Messages[1].Text() != "好了" {
		t.Fatalf("final answer = %q", s.Messages[1].Text())
	}
	// Retry accounting on the tree: one step container, one error child, the
	// result beside it; usage booked from the successful call.
	if s.Turns != 1 {
		t.Fatalf("turns = %d", s.Turns)
	}
	stats := trace.StatsOf(s.Trace)
	if stats.Steps != 1 || stats.Errors != 1 || stats.Retries != 1 {
		t.Fatalf("stats = %+v", stats)
	}
	if s.SessionUsage.Input != 10 || s.SessionUsage.Output != 2 {
		t.Fatalf("session usage = %+v", s.SessionUsage)
	}
}

// The request-assembly seam: a plugin rewrites the assembled request (system
// prompt) before it hits the wire; the core default (nil hook) sends the
// state-assembled request byte-for-byte, head stable.
func TestKernelAssembleRequestSeam(t *testing.T) {
	cap := &capturedRequest{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := readAllBody(r)
		cap.record(r, body)
		sseOK(w)
	}))
	defer srv.Close()
	cfgP := provider.LoadPiConfigWithEnv(writeKernelTestConfig2(t, srv.URL), map[string]string{})
	resolved, err := cfgP.Resolve("test", "test-model", "", "")
	if err != nil {
		t.Fatal(err)
	}
	hooked := false
	agent := kernelAgent(t, KernelConfig{
		Client:  provider.NewClient(resolved),
		Options: provider.ChatOptionsDefaults(),
		AssembleRequest: func(snap state.AgentState, req *provider.ChatRequest) {
			hooked = true
			if req.System != "你是助手" {
				t.Errorf("hook should see the state-assembled system prompt, got %q", req.System)
			}
			req.System = "插件改写的 system prompt"
		},
	})
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查"}})
	if !hooked {
		t.Fatal("the assembly hook never ran")
	}
	head, _ := cap.lastBody()["messages"].([]any)
	if len(head) == 0 {
		t.Fatal("no messages on the wire")
	}
	m0, _ := head[0].(map[string]any)
	if m0["role"] != "system" || m0["content"] != "插件改写的 system prompt" {
		t.Fatalf("head = %v", m0)
	}
	// The seam is per-request: state keeps the original prompt.
	if agent.State().Prompt.SystemPrompt != "你是助手" {
		t.Fatal("state prompt must stay untouched")
	}
}

// The unattended predicate is a passthrough hook: true appends the tail note
// (system tail, head untouched); the kernel never hardcodes it (P4 lands in
// phase 5, the seam lives here).
func TestKernelUnattendedHookPassthrough(t *testing.T) {
	cap := &capturedRequest{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := readAllBody(r)
		cap.record(r, body)
		sseOK(w)
	}))
	defer srv.Close()
	cfgP := provider.LoadPiConfigWithEnv(writeKernelTestConfig2(t, srv.URL), map[string]string{})
	resolved, err := cfgP.Resolve("test", "test-model", "", "")
	if err != nil {
		t.Fatal(err)
	}
	agent := kernelAgent(t, KernelConfig{
		Client:  provider.NewClient(resolved),
		Options: provider.ChatOptionsDefaults(),
		Hooks:   provider.ProviderHooks{Unattended: func() bool { return true }},
	})
	mustSend(t, agent, action.UserMessageAction{Input: action.UserInput{Text: "查"}})
	msgs, _ := cap.lastBody()["messages"].([]any)
	if len(msgs) != 3 {
		t.Fatalf("messages = %d (head + user + tail note)", len(msgs))
	}
	// The note rides at the TAIL of the whole history (after the user line):
	// head and history stay byte-stable for prefix caching.
	tail, _ := msgs[2].(map[string]any)
	if tail["role"] != "system" ||
		!strings.Contains(tail["content"].(string), "running unattended") {
		t.Fatalf("tail = %v", tail)
	}
	head, _ := msgs[0].(map[string]any)
	user, _ := msgs[1].(map[string]any)
	if head["content"] != "你是助手" || user["role"] != "user" {
		t.Fatalf("head/user must stay byte-stable: %v %v", head, user)
	}
}

func readAllBody(r *http.Request) ([]byte, error) {
	return io.ReadAll(r.Body)
}
