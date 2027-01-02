package provider

import (
	"bufio"
	"bytes"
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

// Phase-1 semantic replay: the recorded golden corpus runs through the real
// stack (config resolve → goaiwrap → guarded stream) against an httptest
// server that asserts each request body byte-identical (after JSON
// normalization) with the recording, replays the recorded SSE bytes honoring
// the recorded chunk boundaries, and feeds the produced messages forward
// between rounds — the same flow the MoonBit recording ran.

func canonicalJSON(t *testing.T, raw []byte) []byte {
	t.Helper()
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatalf("normalize: %v", err)
	}
	out, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("canonicalize: %v", err)
	}
	return out
}

// goldenFixture is the parts of the corpus the replay needs.
type goldenFixture struct {
	systemHead string
	systemNote string
	userText   string
	tools      []PromptToolDefinition
}

func loadGoldenFixture(t *testing.T) goldenFixture {
	t.Helper()
	var req struct {
		System []struct {
			Text string `json:"text"`
		} `json:"system"`
		Messages []struct {
			Role    string          `json:"role"`
			Content json.RawMessage `json:"content"`
		} `json:"messages"`
		Tools []struct {
			Name        string          `json:"name"`
			Description string          `json:"description"`
			Parameters  json.RawMessage `json:"input_schema"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(goldenFile(t, "round-1", "request.json"), &req); err != nil {
		t.Fatalf("request.json: %v", err)
	}
	if len(req.System) != 2 {
		t.Fatalf("golden system must carry head + unattended note, got %d blocks", len(req.System))
	}
	var user string
	if err := json.Unmarshal(req.Messages[0].Content, &user); err != nil {
		t.Fatalf("user content: %v", err)
	}
	tools := make([]PromptToolDefinition, len(req.Tools))
	for i, tool := range req.Tools {
		tools[i] = PromptToolDefinition{
			Name:        tool.Name,
			Description: tool.Description,
			Parameters:  string(tool.Parameters),
		}
	}
	return goldenFixture{
		systemHead: req.System[0].Text,
		systemNote: req.System[1].Text,
		userText:   user,
		tools:      tools,
	}
}

// replayServer serves the recorded rounds and asserts request bodies.
type replayServer struct {
	t      *testing.T
	mu     sync.Mutex
	round  int
	bodies []string
	srv    *httptest.Server
}

func newReplayServer(t *testing.T) *replayServer {
	rs := &replayServer{t: t}
	mux := http.NewServeMux()
	mux.HandleFunc("/", rs.handle)
	rs.srv = httptest.NewServer(mux)
	t.Cleanup(rs.srv.Close)
	return rs
}

func (rs *replayServer) handle(w http.ResponseWriter, r *http.Request) {
	rs.t.Helper()
	body := readAllBody(rs.t, r)

	// The recorded HTTP contract: auth + version headers, /v1/messages path.
	if got := r.Header.Get("anthropic-version"); got != "2023-06-01" {
		http.Error(w, "bad anthropic-version", http.StatusBadRequest)
		return
	}
	if r.Header.Get("x-api-key") == "" {
		http.Error(w, "missing x-api-key", http.StatusBadRequest)
		return
	}
	if r.URL.Path != "/v1/messages" {
		http.Error(w, "bad path", http.StatusNotFound)
		return
	}

	rs.mu.Lock()
	round := rs.round + 1
	rs.round = round
	rs.bodies = append(rs.bodies, string(body))
	rs.mu.Unlock()

	if round > 2 {
		http.Error(w, "too many rounds", http.StatusBadRequest)
		return
	}
	want := canonicalJSON(rs.t, goldenFile(rs.t, fmt.Sprintf("round-%d", round), "request.json"))
	if !bytes.Equal(canonicalJSON(rs.t, body), want) {
		rs.t.Fatalf("round-%d request body mismatch:\n got: %s\nwant: %s", round, body, want)
	}

	sse := goldenFile(rs.t, fmt.Sprintf("round-%d", round), "response.sse")
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)
	// Honor the recorded chunk boundaries (bytes at least; the recorded
	// relative timings are irrelevant for replay).
	ledger := 0
	sc := bufio.NewScanner(bytes.NewReader(goldenFile(rs.t, fmt.Sprintf("round-%d", round), "response.chunks.jsonl")))
	for sc.Scan() {
		var c struct {
			Bytes int `json:"bytes"`
		}
		if err := json.Unmarshal(sc.Bytes(), &c); err != nil {
			rs.t.Fatalf("chunks: %v", err)
		}
		if ledger+c.Bytes > len(sse) {
			rs.t.Fatalf("chunk ledger exceeds sse size")
		}
		_, _ = w.Write(sse[ledger : ledger+c.Bytes])
		ledger += c.Bytes
		if flusher != nil {
			flusher.Flush()
		}
		time.Sleep(time.Millisecond)
	}
}

func (rs *replayServer) URL() string { return rs.srv.URL }

func goldenConfig(t *testing.T, baseURL string) *PiConfig {
	t.Helper()
	models := `{"providers":{"golden":{"baseUrl":"` + baseURL +
		`","apiKey":"golden-recording-key","api":"anthropic-messages",` +
		`"models":[{"id":"golden-mock","name":"golden-mock"}]}}}`
	dir := writeTestConfig(t, models, "", "")
	cfg := LoadPiConfigWithEnv(dir, map[string]string{})
	if len(cfg.Diagnostics) != 0 {
		t.Fatalf("config diagnostics: %v", cfg.Diagnostics)
	}
	return cfg
}

type eventCollector struct {
	mu       sync.Mutex
	content  strings.Builder
	thinking strings.Builder
}

func (e *eventCollector) hooks() ProviderHooks {
	h := NoopHooks()
	// The recording ran headless: the unattended note rides on every request.
	h.Unattended = func() bool { return true }
	h.OnContent = func(text string) {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.content.WriteString(text)
	}
	h.OnThinking = func(text string) {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.thinking.WriteString(text)
	}
	return h
}

func readAllBody(t *testing.T, r *http.Request) []byte {
	t.Helper()
	defer func() { _ = r.Body.Close() }()
	buf := &bytes.Buffer{}
	_, _ = buf.ReadFrom(r.Body)
	return buf.Bytes()
}

func TestGoldenAnthropicBasicReplay(t *testing.T) {
	fixture := loadGoldenFixture(t)
	// The recording ran headless: the second system block must be exactly the
	// unattended note the wrapper appends.
	if fixture.systemNote != UnattendedNote {
		t.Fatalf("recorded note differs from UnattendedNote:\n%q\n%q", fixture.systemNote, UnattendedNote)
	}

	rs := newReplayServer(t)
	cfg := goldenConfig(t, rs.URL())

	resolved, err := cfg.Resolve("golden", "golden-mock", "", "")
	if err != nil {
		t.Fatalf("resolve: %v", err)
	}
	if resolved.Protocol != ProtocolAnthropicMessages {
		t.Fatalf("protocol = %s", resolved.Protocol.Name())
	}
	client := NewClient(resolved)

	opts := ChatOptionsDefaults()
	hooks := (&eventCollector{}).hooks()

	// Round 1: user prompt → thinking + text + one tool call.
	req1 := &ChatRequest{
		System:   fixture.systemHead,
		Messages: []ChatMessage{UserMessage(TextBlock(fixture.userText))},
		Tools:    fixture.tools,
	}
	out1 := RunChat(context.Background(), client, req1, opts, hooks)
	if out1.Failure != nil {
		t.Fatalf("round 1 failed: %+v", out1.Failure)
	}
	if out1.Message == nil {
		t.Fatal("round 1 produced no message")
	}
	m1 := out1.Message
	if m1.Thinking() != "先跑一下 echo。" {
		t.Fatalf("thinking = %q", m1.Thinking())
	}
	if m1.Text() != "我来执行。" {
		t.Fatalf("text = %q", m1.Text())
	}
	calls := m1.ToolCalls()
	if len(calls) != 1 || calls[0].ID != "toolu_mock_1" || calls[0].Name != "bash" {
		t.Fatalf("calls: %+v", calls)
	}
	if calls[0].Arguments != `{"command": "echo hello"}` {
		t.Fatalf("arguments = %q", calls[0].Arguments)
	}
	if m1.StopReason != StopToolUse {
		t.Fatalf("stop reason = %q", m1.StopReason)
	}
	if m1.Usage.Input != 321 || m1.Usage.Output != 42 || m1.Usage.Reasoning != 9 ||
		m1.Usage.CacheRead != 0 || m1.Usage.CacheCreation != 0 || m1.Usage.Total != 363 {
		t.Fatalf("round-1 usage: %+v", m1.Usage)
	}

	// Round 2: feed the tool result back (the kernel's next step).
	req2 := &ChatRequest{
		System: fixture.systemHead,
		Messages: []ChatMessage{
			UserMessage(TextBlock(fixture.userText)),
			AssistantMsg(TextBlock("我来执行。"), ToolCallBlock(calls[0])),
			ToolResultMsg(ToolResult{ToolCallID: calls[0].ID, Content: "hello\n"}),
		},
		Tools: fixture.tools,
	}
	hooks2 := (&eventCollector{}).hooks()
	out2 := RunChat(context.Background(), client, req2, opts, hooks2)
	if out2.Failure != nil {
		t.Fatalf("round 2 failed: %+v", out2.Failure)
	}
	m2 := out2.Message
	if m2.Text() != "输出是 hello。" || m2.Thinking() != "" {
		t.Fatalf("round-2 text/thinking: %q / %q", m2.Text(), m2.Thinking())
	}
	if m2.StopReason != StopStop {
		t.Fatalf("round-2 stop reason = %q", m2.StopReason)
	}
	// usage.json last_step: round 2's step usage.
	if m2.Usage.Input != 410 || m2.Usage.Output != 12 || m2.Usage.Reasoning != 0 {
		t.Fatalf("round-2 usage: %+v", m2.Usage)
	}

	// usage.json session_cumulative: sum across rounds.
	total := AddUsage(m1.Usage, m2.Usage)
	if total.Input != 731 || total.Output != 54 || total.Reasoning != 9 ||
		total.CacheRead != 0 || total.CacheCreation != 0 || total.Total != 785 {
		t.Fatalf("session cumulative: %+v", total)
	}
	// No cost table in the recording's models.json → cost 0 ("cost": null).
	if total.Cost != 0 {
		t.Fatalf("cost = %v, want 0", total.Cost)
	}

	// The two request bodies the stack actually sent.
	if len(rs.bodies) != 2 {
		t.Fatalf("rounds observed = %d", len(rs.bodies))
	}
}
