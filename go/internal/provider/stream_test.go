package provider

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// mock-mode tests porting the recording proxy's mock script modes (plan
// §3.1 phase 1 acceptance 2): --split (SSE data split across lines),
// --ping (heartbeat comments that must NOT extend the idle budget),
// --crlf, --no-stop (truncation), --status 401|429|529 — plus the guard
// behaviors (TTFT, total cap, abort semantics) and the no-retry rule.

// testClient resolves a client against a test server URL with a models.json
// fixture. protocol selects the line.
func testClient(t *testing.T, protocol, baseURL string) *Client {
	t.Helper()
	api := protocol
	models := `{"providers":{"test":{"baseUrl":"` + baseURL + `","apiKey":"test-key","api":"` + api +
		`","models":[{"id":"test-model","name":"Test","reasoning":true,` +
		`"thinkingLevelMap":{"off":null},"compat":{"thinkingFormat":"` + testThinkingFormat(protocol) + `"}}]}}}`
	dir := writeTestConfig(t, models, "", "")
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})
	resolved, err := cfg.Resolve("test", "test-model", "", "")
	if err != nil {
		t.Fatalf("resolve: %v", err)
	}
	return NewClient(resolved)
}

func testThinkingFormat(protocol string) string {
	if protocol == "anthropic-messages" {
		return "openai" // anthropic line: thinking goes through the plan, not this field
	}
	return "openai"
}

func testTools() []PromptToolDefinition {
	return []PromptToolDefinition{{
		Name:        "bash",
		Description: "Run a command",
		Parameters:  `{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}`,
	}}
}

// sseEvent is one SSE frame for mock responses.
type sseEvent struct {
	event string
	data  string
}

func writeSSE(t *testing.T, w http.ResponseWriter, frames []sseEvent, opts sseOptions) {
	t.Helper()
	w.Header().Set("Content-Type", "text/event-stream")
	w.WriteHeader(http.StatusOK)
	var b strings.Builder
	for _, f := range frames {
		if opts.crlf {
			b.WriteString("event: " + f.event + "\r\ndata: " + f.data + "\r\n\r\n")
		} else {
			b.WriteString("event: " + f.event + "\ndata: " + f.data + "\n\n")
		}
	}
	if _, err := w.Write([]byte(b.String())); err != nil {
		t.Errorf("write sse: %v", err)
	}
}

type sseOptions struct {
	crlf bool
}

// --- request capture shared by wire-shape tests ---

type capturedRequest struct {
	mu    sync.Mutex
	path  string
	body  map[string]any
	count int
}

func (c *capturedRequest) record(r *http.Request, body []byte) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.path = r.URL.Path
	c.count++
	c.body = map[string]any{}
	_ = json.Unmarshal(body, &c.body)
}

func serveCapture(t *testing.T, sse func(w http.ResponseWriter)) (*httptest.Server, *capturedRequest) {
	t.Helper()
	cap := &capturedRequest{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := readAllBody(t, r)
		cap.record(r, body)
		sse(w)
	}))
	t.Cleanup(srv.Close)
	return srv, cap
}

func runChat(t *testing.T, client *Client, req *ChatRequest, opts ChatOptions, hooks ProviderHooks) Outcome {
	t.Helper()
	return RunChat(context.Background(), client, req, opts, hooks)
}

// --- wire shape: openai-completions ---

func TestOpenAIWireShape(t *testing.T) {
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"chunk", `{"choices":[{"index":0,"delta":{"content":"hi"}}]}`},
			{"chunk", `{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12}}`},
			{"chunk", `[DONE]`},
		}, sseOptions{})
	})
	client := testClient(t, "openai-completions", srv.URL)

	// deepseek-format thinking (off mapped to explicit null → nothing) and a
	// chat history with tool calls.
	opts := ChatOptionsDefaults()
	opts.ThinkingLevel = "off"
	req := &ChatRequest{
		System: "be brief",
		Messages: []ChatMessage{
			UserMessage(TextBlock("list files")),
			AssistantMsg(TextBlock("running"), ToolCallBlock(ToolCall{ID: "call_1", Name: "bash", Arguments: `{"command":"ls"}`})),
			ToolResultMsg(ToolResult{ToolCallID: "call_1", Content: "a.txt", IsError: true}),
			UserMessage(TextBlock("thanks")),
		},
		Tools: testTools(),
	}
	out := runChat(t, client, req, opts, NoopHooks())
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}

	if cap.count != 1 {
		t.Fatalf("upstream hit %d times, want 1 (no internal retry)", cap.count)
	}
	if cap.path != "/chat/completions" {
		t.Fatalf("path = %q (Responses must stay off)", cap.path)
	}
	body := cap.body
	if body["model"] != "test-model" || body["stream"] != true {
		t.Fatalf("model/stream: %v %v", body["model"], body["stream"])
	}
	// The useResponsesAPI selector is consumed by goai and never hits the wire;
	// what matters is the path above and the absence of stateful keys.
	for _, key := range []string{"store", "previous_response_id"} {
		if _, ok := body[key]; ok {
			t.Fatalf("chat body must not carry %s: %v", key, body)
		}
	}
	// max_tokens field from the default compat; unset → omitted (MoonBit
	// parity: no default on the OpenAI line).
	if _, ok := body["max_tokens"]; ok {
		t.Fatalf("max_tokens must be omitted when unset: %v", body["max_tokens"])
	}
	if _, ok := body["max_completion_tokens"]; ok {
		t.Fatalf("max_completion_tokens must not appear: %v", body)
	}
	// system head as first message; mid-system kept in place; unattended off.
	msgs, _ := body["messages"].([]any)
	if len(msgs) != 5 {
		t.Fatalf("messages = %d, want 5 (system head + 4 history)", len(msgs))
	}
	m0, _ := msgs[0].(map[string]any)
	if m0["role"] != "system" || m0["content"] != "be brief" {
		t.Fatalf("head system: %v", m0)
	}
	m2, _ := msgs[2].(map[string]any)
	if m2["role"] != "assistant" {
		t.Fatalf("assistant: %v", m2)
	}
	calls, _ := m2["tool_calls"].([]any)
	if len(calls) != 1 {
		t.Fatalf("tool_calls: %v", m2)
	}
	call, _ := calls[0].(map[string]any)
	fn, _ := call["function"].(map[string]any)
	if call["id"] != "call_1" || fn["name"] != "bash" {
		t.Fatalf("tool call: %v", call)
	}
	m3, _ := msgs[3].(map[string]any)
	if m3["role"] != "tool" || m3["tool_call_id"] != "call_1" || m3["content"] != "a.txt" {
		t.Fatalf("tool result: %v", m3)
	}
	// X12: no tool-result name field even when the tool result errored.
	if _, ok := m3["name"]; ok {
		t.Fatalf("tool result must not carry name (X12): %v", m3)
	}
	if _, ok := body["tools"]; !ok {
		t.Fatal("tools must be present")
	}
	// usage: input already excludes cache on this line; six-field total recomputed.
	u := out.Message.Usage
	if u.Input != 10 || u.Output != 2 || u.Total != 12 {
		t.Fatalf("usage: %+v", u)
	}
}

func TestOpenAIWireShapeThinkingInjection(t *testing.T) {
	// qwen format: enable_thinking passes through verbatim as an unknown key.
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"chunk", `{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}`},
			{"chunk", `[DONE]`},
		}, sseOptions{})
	})
	models := `{"providers":{"qwen":{"baseUrl":"` + srv.URL + `","apiKey":"k","models":[{"id":"q","reasoning":true,"compat":{"thinkingFormat":"qwen"}}]}}}`
	cfg := LoadPiConfigWithEnv(writeTestConfig(t, models, "", ""), map[string]string{})
	resolved, err := cfg.Resolve("qwen", "q", "", "")
	if err != nil {
		t.Fatalf("resolve: %v", err)
	}
	client := NewClient(resolved)

	opts := ChatOptionsDefaults()
	opts.ThinkingLevel = "high"
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		opts, NoopHooks())
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}
	if cap.body["enable_thinking"] != true {
		t.Fatalf("enable_thinking passthrough: %v", cap.body)
	}
	if _, ok := cap.body["thinking"]; ok {
		t.Fatalf("qwen must not carry thinking object: %v", cap.body)
	}
}

func TestOpenAIResponsesWireShape(t *testing.T) {
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"response.output_text.delta", `{"type":"response.output_text.delta","delta":"hey"}`},
			{"response.completed", `{"type":"response.completed","response":{"usage":{"input_tokens":5,"output_tokens":3,"total_tokens":8}}}`},
		}, sseOptions{})
	})
	client := testClient(t, "openai-responses", srv.URL)
	out := runChat(t, client, &ChatRequest{System: "s", Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure != nil {
		t.Fatalf("responses chat failed: %+v", out.Failure)
	}
	if cap.path != "/responses" {
		t.Fatalf("path = %q", cap.path)
	}
	// Stateless full-input: no previous_response_id / store.
	for _, key := range []string{"previous_response_id", "store", "goaiAutoPreviousResponseID"} {
		if _, ok := cap.body[key]; ok {
			t.Fatalf("responses body must not carry %s: %v", key, cap.body)
		}
	}
	if _, ok := cap.body["input"]; !ok {
		t.Fatalf("responses body missing input: %v", cap.body)
	}
}

// --- anthropic wire shape (beyond golden): adaptive thinking + system folding ---

func TestAnthropicWireShapeThinkingAndSystem(t *testing.T) {
	// mid-history system + adaptive thinking + unattended note.
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"message_start", `{"type":"message_start","message":{"usage":{"input_tokens":9,"output_tokens":1}}}`},
			{"content_block_start", `{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`},
			{"content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}`},
			{"content_block_stop", `{"type":"content_block_stop","index":0}`},
			{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":11,"output_tokens":2}}`},
			{"message_stop", `{"type":"message_stop"}`},
		}, sseOptions{})
	})
	models := `{"providers":{"cla":{"baseUrl":"` + srv.URL + `","apiKey":"k","api":"anthropic-messages",` +
		`"models":[{"id":"c","reasoning":true,"compat":{"forceAdaptiveThinking":true}}]}}}`
	cfg := LoadPiConfigWithEnv(writeTestConfig(t, models, "", ""), map[string]string{})
	resolved, _ := cfg.Resolve("cla", "c", "", "")
	client := NewClient(resolved)

	hooks := NoopHooks()
	hooks.Unattended = func() bool { return true }
	req := &ChatRequest{
		System: "head",
		Messages: []ChatMessage{
			UserMessage(TextBlock("q1")),
			SystemMsg(TextBlock("mid-session instruction")),
			UserMessage(TextBlock("q2")),
		},
	}
	opts := ChatOptionsDefaults()
	opts.ThinkingLevel = "high"
	out := runChat(t, client, req, opts, hooks)
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}

	body := cap.body
	sys, ok := body["system"].([]any)
	if !ok || len(sys) != 3 {
		t.Fatalf("system must fold head + mid-system + note into 3 blocks: %v", body["system"])
	}
	if s0, _ := sys[0].(map[string]any); s0["text"] != "head" {
		t.Fatalf("system[0]: %v", s0)
	}
	if s1, _ := sys[1].(map[string]any); s1["text"] != "mid-session instruction" {
		t.Fatalf("system[1]: %v", s1)
	}
	if s2, _ := sys[2].(map[string]any); s2["text"] != UnattendedNote {
		t.Fatalf("system[2] note: %v", s2)
	}
	th, ok := body["thinking"].(map[string]any)
	if !ok || th["type"] != "adaptive" {
		t.Fatalf("adaptive thinking: %v", body["thinking"])
	}
	oc, ok := body["output_config"].(map[string]any)
	if !ok || oc["effort"] != "high" {
		t.Fatalf("output_config.effort: %v", body["output_config"])
	}
	// Two-beat usage: message_delta's input 11 replaces message_start's 9.
	if u := out.Message.Usage; u.Input != 11 || u.Output != 2 || u.Total != 13 {
		t.Fatalf("usage: %+v", u)
	}
}

func TestAnthropicToolLoopDowngradesThinking(t *testing.T) {
	var noticesSeen []string
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"message_start", `{"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1}}}`},
			{"content_block_start", `{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"bash","input":{}}}`},
			{"content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"command\": \"ls\"}"}}`},
			{"content_block_stop", `{"type":"content_block_stop","index":0}`},
			{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":6}}`},
			{"message_stop", `{"type":"message_stop"}`},
		}, sseOptions{})
	})
	models := `{"providers":{"cla":{"baseUrl":"` + srv.URL + `","apiKey":"k","api":"anthropic-messages",` +
		`"models":[{"id":"c","reasoning":true}]}}}`
	cfg := LoadPiConfigWithEnv(writeTestConfig(t, models, "", ""), map[string]string{})
	resolved, _ := cfg.Resolve("cla", "c", "", "")
	client := NewClient(resolved)

	history := []ChatMessage{
		UserMessage(TextBlock("run")),
		AssistantMsg(ToolCallBlock(ToolCall{ID: "prev", Name: "bash", Arguments: "{}"})),
		ToolResultMsg(ToolResult{ToolCallID: "prev"}),
	}
	req := &ChatRequest{System: "s", Messages: history, Tools: testTools()}
	hooks := NoopHooks()
	hooks.OnThinking = func(string) {}
	opts := ChatOptionsDefaults()
	opts.ThinkingLevel = "high"
	out := runChat(t, client, req, opts, hooks)
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}
	// Budget thinking omitted in the tool loop + one-time notice.
	if _, ok := cap.body["thinking"]; ok {
		t.Fatalf("thinking must be omitted in tool loop: %v", cap.body["thinking"])
	}
	found := false
	for _, n := range append(out.Notices, noticesSeen...) {
		if strings.Contains(n, "thinking omitted in tool loop") {
			found = true
		}
	}
	if !found {
		t.Fatalf("downgrade notice missing: %v", out.Notices)
	}
	// Tool call assembled from fragments.
	calls := out.Message.ToolCalls()
	if len(calls) != 1 || calls[0].Name != "bash" || calls[0].Arguments != `{"command": "ls"}` {
		t.Fatalf("calls: %+v", calls)
	}
	if out.Message.StopReason != StopToolUse {
		t.Fatalf("stop = %q", out.Message.StopReason)
	}
}

// --- idle timeout semantics (#62) ---

func TestIdleTimeoutIgnoresHeartbeats(t *testing.T) {
	// Heartbeat comments every 40ms keep the connection alive but must not
	// extend the idle budget (150ms): the call must fail with the idle wording.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		deadline := time.Now().Add(600 * time.Millisecond)
		for time.Now().Before(deadline) {
			select {
			case <-r.Context().Done():
				return
			default:
			}
			_, _ = w.Write([]byte(": ping\n\n"))
			if flusher != nil {
				flusher.Flush()
			}
			time.Sleep(40 * time.Millisecond)
		}
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)

	opts := ChatOptionsDefaults()
	opts.IdleTimeoutMs = 150
	start := time.Now()
	out := runChat(t, client, &ChatRequest{System: "s", Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		opts, NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindTimeout {
		t.Fatalf("outcome: %+v", out)
	}
	if !strings.Contains(out.Failure.Error, "空闲超时") {
		t.Fatalf("idle wording: %q", out.Failure.Error)
	}
	if elapsed := time.Since(start); elapsed > 400*time.Millisecond {
		t.Fatalf("idle timer fired too late: %v", elapsed)
	}
}

func TestModelEventsExtendIdle(t *testing.T) {
	// Real text deltas every 60ms for ~300ms then finish: with idle 150ms the
	// stream must complete — deltas extend the deadline, heartbeats do not.
	frames := []sseEvent{}
	for i := 0; i < 5; i++ {
		frames = append(frames, sseEvent{"content_block_delta",
			`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x"}}`})
	}
	frames = append(frames,
		sseEvent{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":1,"output_tokens":5}}`},
		sseEvent{"message_stop", `{"type":"message_stop"}`},
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		for _, f := range frames {
			_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", f.event, f.data)
			if flusher != nil {
				flusher.Flush()
			}
			time.Sleep(60 * time.Millisecond)
		}
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	opts := ChatOptionsDefaults()
	opts.IdleTimeoutMs = 150
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}}, opts, NoopHooks())
	if out.Failure != nil {
		t.Fatalf("stream must complete when deltas keep arriving: %+v", out.Failure)
	}
	if out.Message.Text() != "xxxxx" || out.Message.Usage.Output != 5 {
		t.Fatalf("message: %+v usage %+v", out.Message, out.Message.Usage)
	}
}

func TestTTFTTimeout(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(500 * time.Millisecond)
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	opts := ChatOptionsDefaults()
	opts.IdleTimeoutMs = 150
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}}, opts, NoopHooks())
	if out.Failure == nil || !strings.Contains(out.Failure.Error, "响应头超时（TTFT）") {
		t.Fatalf("outcome: %+v", out)
	}
}

func TestTotalTimeoutCapsInfiniteStream(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		for i := 0; i < 200; i++ {
			select {
			case <-r.Context().Done():
				return
			default:
			}
			_, _ = fmt.Fprintf(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}\n\n")
			if flusher != nil {
				flusher.Flush()
			}
			time.Sleep(30 * time.Millisecond)
		}
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	opts := ChatOptionsDefaults()
	opts.IdleTimeoutMs = 60000 // deltas keep arriving: idle never fires
	opts.MaxCallTimeMs = 300   // the hard cap does
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}}, opts, NoopHooks())
	if out.Failure == nil || !strings.Contains(out.Failure.Error, "总时长超限") {
		t.Fatalf("outcome: %+v", out)
	}
	if out.Failure.Kind != KindTimeout || out.Failure.Cause != CauseTimeout {
		t.Fatalf("kind/cause: %+v", out.Failure)
	}
}

// --- abort semantics ---

func TestAbortKeepsPartialText(t *testing.T) {
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		_, _ = fmt.Fprintf(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"partial text\"}}\n\n")
		if flusher != nil {
			flusher.Flush()
		}
		<-release
	}))
	t.Cleanup(func() { close(release); srv.Close() })
	client := testClient(t, "anthropic-messages", srv.URL)

	hooks := NoopHooks()
	aborted := false
	hooks.ShouldAbort = func() bool {
		aborted = true
		return aborted
	}
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), hooks)
	if out.Failure != nil {
		t.Fatalf("partial output must be kept, got failure: %+v", out.Failure)
	}
	m := out.Message
	// Tool-call blocks stripped, text kept, stop reason aborted.
	if m.Text() != "partial text" || m.StopReason != StopAborted {
		t.Fatalf("aborted message: %+v (stop %q)", m, m.StopReason)
	}
}

func TestAbortWithNothingKept(t *testing.T) {
	// The server holds the stream open so the abort poll (not an EOF race)
	// decides the outcome.
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		<-release
	}))
	t.Cleanup(func() { close(release); srv.Close() })
	client := testClient(t, "anthropic-messages", srv.URL)
	hooks := NoopHooks()
	hooks.ShouldAbort = func() bool { return true }
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), hooks)
	if out.Failure == nil || out.Failure.Kind != KindAborted || out.Failure.Cause != CauseUser {
		t.Fatalf("outcome: %+v", out)
	}
}

// --- mock full modes ---

func TestMockSplitAcrossChunks(t *testing.T) {
	// --split: one SSE event's bytes arrive in several network chunks with
	// the chunk boundary cutting mid-line; the line reassembler must cope.
	payload := "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"split\"}}\n\n"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		flusher, _ := w.(http.Flusher)
		b := []byte(payload)
		cut := strings.Index(payload, "\"index\"")
		_, _ = w.Write(b[:cut])
		if flusher != nil {
			flusher.Flush()
		}
		_, _ = w.Write(b[cut:])
		if flusher != nil {
			flusher.Flush()
		}
		_, _ = fmt.Fprintf(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}\n\n")
		_, _ = fmt.Fprintf(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure != nil || out.Message.Text() != "split" {
		t.Fatalf("chunk-split payload: %+v (%+v)", out.Failure, out.Message)
	}
}

func TestMockCRLF(t *testing.T) {
	srv, _ := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"message_start", `{"type":"message_start","message":{"usage":{"input_tokens":1,"output_tokens":1}}}`},
			{"content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"crlf"}}`},
			{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}`},
			{"message_stop", `{"type":"message_stop"}`},
		}, sseOptions{crlf: true})
	})
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure != nil || out.Message.Text() != "crlf" {
		t.Fatalf("crlf stream: %+v (%+v)", out.Failure, out.Message)
	}
}

func TestMockNoStopTruncation(t *testing.T) {
	// Stream closes with neither finish reason nor content → network failure
	// with the anthropic truncation wording.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n"))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindNetwork {
		t.Fatalf("outcome: %+v", out)
	}
	if !strings.Contains(out.Failure.Error, "stream ended before message_stop") {
		t.Fatalf("truncation wording: %q", out.Failure.Error)
	}
}

func TestMockNoStopWithContentDeliversPart(t *testing.T) {
	// MoonBit semantics: truncated stream WITH text is not an error — the
	// partial message is delivered as-is.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"kept\"}}\n\n"))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure != nil || out.Message.Text() != "kept" {
		t.Fatalf("outcome: %+v (%+v)", out.Failure, out.Message)
	}
}

// --- --status modes: classification through the real HTTP path ---

func TestStatus401Auth(t *testing.T) {
	for _, protocol := range []string{"anthropic-messages", "openai-completions"} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":{"type":"authentication_error","message":"invalid x-api-key"}}`))
		}))
		t.Cleanup(srv.Close)
		client := testClient(t, protocol, srv.URL)
		out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
			ChatOptionsDefaults(), NoopHooks())
		if out.Failure == nil || out.Failure.Kind != KindAuth || IsRetryable(out.Failure.Kind) {
			t.Fatalf("%s: %+v", protocol, out.Failure)
		}
		if !strings.Contains(out.Failure.Error, "http 401") {
			t.Fatalf("%s wording: %q", protocol, out.Failure.Error)
		}
	}
}

func TestStatus429Retryable(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusTooManyRequests)
		_, _ = w.Write([]byte(`{"error":{"type":"rate_limit_error","message":"Rate limited"}}`))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindNetwork || !IsRetryable(out.Failure.Kind) {
		t.Fatalf("outcome: %+v", out.Failure)
	}
	// The anthropic envelope type refines the wording; retry stays with the kernel.
	if !strings.Contains(out.Failure.Error, "http 429: rate_limit_error: Rate limited") {
		t.Fatalf("wording: %q", out.Failure.Error)
	}
}

func TestStatus529Overloaded(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(529)
		_, _ = w.Write([]byte(`{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}`))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindNetwork {
		t.Fatalf("outcome: %+v", out.Failure)
	}
	if !strings.Contains(out.Failure.Error, "http 529: overloaded_error: Overloaded") {
		t.Fatalf("wording: %q", out.Failure.Error)
	}
}

func TestOverflowTriggersNonRetryableModel(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 250000 tokens > 200000 maximum"}}`))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindModel || IsRetryable(out.Failure.Kind) {
		t.Fatalf("outcome: %+v", out.Failure)
	}
	// The verbatim message must survive for the loop's compaction trigger.
	if !strings.Contains(out.Failure.Error, "prompt is too long") {
		t.Fatalf("overflow text: %q", out.Failure.Error)
	}
}

func TestInStreamAnthropicErrorEvent(t *testing.T) {
	// data: {"type":"error",...} after a 200: classified by the error.type
	// table (rate_limit → network), stream ends immediately.
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down\"}}\n\n"))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindNetwork {
		t.Fatalf("outcome: %+v", out.Failure)
	}
	if !strings.Contains(out.Failure.Error, "rate_limit_error: slow down") {
		t.Fatalf("wording: %q", out.Failure.Error)
	}
}

// --- review round: F1 / F2 / F3 / F5 / S8 ---

// T23 port: the unattended tail note rides as a trailing system message on
// the OpenAI lines; with the hook false the request bytes are unchanged.
func TestOpenAIUnattendedNoteT23(t *testing.T) {
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"chunk", `{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}`},
			{"chunk", `[DONE]`},
		}, sseOptions{})
	})
	client := testClient(t, "openai-completions", srv.URL)
	req := &ChatRequest{
		System:   "head",
		Messages: []ChatMessage{UserMessage(TextBlock("q")), AssistantMsg(TextBlock("a"))},
	}

	// Note on: last message is the note system message.
	on := NoopHooks()
	on.Unattended = func() bool { return true }
	out := runChat(t, client, req, ChatOptionsDefaults(), on)
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}
	msgs, _ := cap.body["messages"].([]any)
	if len(msgs) != 4 {
		t.Fatalf("messages = %d, want 4 (head + 2 history + note)", len(msgs))
	}
	last, _ := msgs[3].(map[string]any)
	if last["role"] != "system" || last["content"] != UnattendedNote {
		t.Fatalf("tail note: %v", last)
	}

	// Note off: history byte-identical to the no-note shape.
	cap.mu.Lock()
	cap.body = nil
	cap.count = 0
	cap.mu.Unlock()
	off := NoopHooks()
	out = runChat(t, client, req, ChatOptionsDefaults(), off)
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}
	msgs, _ = cap.body["messages"].([]any)
	if len(msgs) != 3 {
		t.Fatalf("messages = %d, want 3 without the note", len(msgs))
	}
	for _, m := range msgs {
		mm, _ := m.(map[string]any)
		if s, _ := mm["content"].(string); s == UnattendedNote {
			t.Fatalf("note leaked with hook off: %v", mm)
		}
	}
}

// F2: OpenAI-shaped in-stream error objects carry a type too — they must go
// through the upstream-wording classifier, never the Anthropic type table.
func TestInStreamOpenAIErrorClassification(t *testing.T) {
	cases := []struct {
		body string
		kind LlmErrorKind
		sub  string
	}{
		{`{"error":{"message":"Upstream request aborted","type":"upstream_error"}}`, KindNetwork, "上游流中报错：Upstream request aborted"},
		{`{"error":{"message":"request timed out","type":"timeout_error"}}`, KindTimeout, "上游流中报错：request timed out"},
	}
	for _, tc := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("data: " + tc.body + "\n\n"))
		}))
		client := testClient(t, "openai-completions", srv.URL)
		out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
			ChatOptionsDefaults(), NoopHooks())
		srv.Close()
		if out.Failure == nil || out.Failure.Kind != tc.kind {
			t.Fatalf("%s: kind = %+v, want %s", tc.body, out.Failure, tc.kind)
		}
		if !strings.Contains(out.Failure.Error, tc.sub) {
			t.Fatalf("%s: wording %q", tc.body, out.Failure.Error)
		}
		if !IsRetryable(out.Failure.Kind) && tc.kind == KindNetwork {
			t.Fatalf("%s must stay retryable", tc.body)
		}
	}
}

// F3: the Anthropic stop_reason matrix. Normal reasons map to stop values;
// refusal and model_context_window_exceeded fail as Model (non-retryable),
// keeping the compaction trigger phrase alive.
func TestAnthropicStopReasonMatrix(t *testing.T) {
	cases := []struct {
		reason  string
		stop    string // expected StopReason; empty = expect a Model failure
		failSub string
	}{
		{"end_turn", StopStop, ""},
		{"stop_sequence", StopStop, ""},
		{"pause_turn", StopStop, ""},
		{"tool_use", StopToolUse, ""},
		{"max_tokens", StopLength, ""},
		{"refusal", "", "model refused"},
		{"model_context_window_exceeded", "", "prompt is too long (model_context_window_exceeded)"},
	}
	for _, tc := range cases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = fmt.Fprintf(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n")
			_, _ = fmt.Fprintf(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}\n\n")
			if tc.reason == "tool_use" {
				// A tool_use stop only maps to toolUse when calls were made.
				_, _ = fmt.Fprintf(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"bash\",\"input\":{}}}\n\n")
				_, _ = fmt.Fprintf(w, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n")
			}
			_, _ = fmt.Fprintf(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"%s\"},\"usage\":{\"output_tokens\":1}}\n\n", tc.reason)
			_, _ = fmt.Fprintf(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
		}))
		client := testClient(t, "anthropic-messages", srv.URL)
		out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
			ChatOptionsDefaults(), NoopHooks())
		srv.Close()
		if tc.stop != "" {
			if out.Failure != nil || out.Message == nil || out.Message.StopReason != tc.stop {
				t.Fatalf("%s: outcome %+v stop %+v, want %s", tc.reason, out.Failure, out.Message, tc.stop)
			}
			continue
		}
		if out.Failure == nil || out.Failure.Kind != KindModel || IsRetryable(out.Failure.Kind) {
			t.Fatalf("%s: outcome %+v, want non-retryable Model failure", tc.reason, out.Failure)
		}
		if !strings.Contains(out.Failure.Error, tc.failSub) {
			t.Fatalf("%s: wording %q, want %q", tc.reason, out.Failure.Error, tc.failSub)
		}
	}
}

// F5: tool function definitions match MoonBit's wire shape exactly — no
// "strict" key (goai's structuredOutputs default adds one).
func TestOpenAIToolDefinitionShape(t *testing.T) {
	srv, cap := serveCapture(t, func(w http.ResponseWriter) {
		writeSSE(t, w, []sseEvent{
			{"chunk", `{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}`},
			{"chunk", `[DONE]`},
		}, sseOptions{})
	})
	client := testClient(t, "openai-completions", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}, Tools: testTools()},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}
	tools, _ := cap.body["tools"].([]any)
	if len(tools) != 1 {
		t.Fatalf("tools = %v", cap.body["tools"])
	}
	tool, _ := tools[0].(map[string]any)
	fn, _ := tool["function"].(map[string]any)
	keys := map[string]bool{}
	for k := range fn {
		keys[k] = true
	}
	if len(keys) != 3 || !keys["name"] || !keys["description"] || !keys["parameters"] {
		t.Fatalf("function keys must be exactly {name, description, parameters}: %v", fn)
	}
}

// S8: both lines send the MoonBit Accept header unless model headers override.
func TestAcceptHeaderPresent(t *testing.T) {
	seen := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen = r.Header.Get("Accept")
		writeSSE(t, w, []sseEvent{
			{"message_start", `{"type":"message_start","message":{"usage":{"input_tokens":1,"output_tokens":1}}}`},
			{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}`},
			{"message_stop", `{"type":"message_stop"}`},
		}, sseOptions{})
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure != nil {
		t.Fatalf("chat failed: %+v", out.Failure)
	}
	if seen != "text/event-stream" {
		t.Fatalf("Accept = %q", seen)
	}
}

// S2: the tap's recorded status restores the "http <code>: <type>:" prefix on
// overflow failures that reach the wrapper as stateless ContextOverflowError.
func TestOverflowKeepsHTTPPrefix(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write([]byte(`{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 250000 tokens > 200000 maximum"}}`))
	}))
	t.Cleanup(srv.Close)
	client := testClient(t, "anthropic-messages", srv.URL)
	out := runChat(t, client, &ChatRequest{Messages: []ChatMessage{UserMessage(TextBlock("hi"))}},
		ChatOptionsDefaults(), NoopHooks())
	if out.Failure == nil || out.Failure.Kind != KindModel {
		t.Fatalf("outcome: %+v", out.Failure)
	}
	if !strings.Contains(out.Failure.Error, "http 400: invalid_request_error: prompt is too long") {
		t.Fatalf("overflow wording: %q", out.Failure.Error)
	}
}
