package provider

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Phase 0 replay smoke for the golden corpus: the files must stay structurally
// replayable (manifest consistency, byte-ledger conservation, SSE frame
// anchors) with the three record surfaces cross-locked (usage totals ==
// SSE message_delta sums, stdout == concatenated text deltas), so phase 1
// can layer semantic comparison on top. The corpus lives at the repo root,
// shared with the MoonBit tree per plan §1.2.

// Forward slashes keep the constant platform-neutral; Go's file APIs accept
// them on Windows too.
const goldenCase = "../../../testdata/golden/provider/anthropic-basic"

func goldenFile(t *testing.T, parts ...string) []byte {
	t.Helper()
	p := filepath.Join(goldenCase, filepath.Join(parts...))
	b, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read golden file: %v", err)
	}
	return b
}

// sseFrames parses a raw response.sse into (event, dataJSON) pairs; non-data
// lines and keepalives are skipped.
func sseFrames(t *testing.T, sse []byte) [][2]string {
	t.Helper()
	var frames [][2]string
	event := ""
	sc := bufio.NewScanner(bytes.NewReader(sse))
	for sc.Scan() {
		line := sc.Text()
		if ev, ok := strings.CutPrefix(line, "event: "); ok {
			event = ev
			continue
		}
		if data, ok := strings.CutPrefix(line, "data: "); ok {
			if event == "" {
				t.Fatalf("data frame without event: %q", line)
			}
			frames = append(frames, [2]string{event, data})
		}
	}
	if err := sc.Err(); err != nil {
		t.Fatalf("sse scan: %v", err)
	}
	return frames
}

type messageDeltaUsage struct {
	InputTokens         int `json:"input_tokens"`
	OutputTokens        int `json:"output_tokens"`
	OutputTokensDetails struct {
		ThinkingTokens int `json:"thinking_tokens"`
	} `json:"output_tokens_details"`
}

func TestGoldenAnthropicBasicManifest(t *testing.T) {
	var m struct {
		Binary struct {
			Commit string `json:"commit"`
		} `json:"binary"`
		Model  string `json:"model"`
		Args   string `json:"args"`
		Rounds int    `json:"rounds"`
	}
	if err := json.Unmarshal(goldenFile(t, "manifest.json"), &m); err != nil {
		t.Fatalf("manifest.json: %v", err)
	}
	if m.Binary.Commit != "2963739" {
		t.Fatalf("binary.commit = %q, want 2963739", m.Binary.Commit)
	}
	if m.Model != "golden-mock" {
		t.Fatalf("model = %q", m.Model)
	}
	if m.Rounds != 2 {
		t.Fatalf("rounds = %d, want 2 (two-round tool round trip)", m.Rounds)
	}
	// Flags are the third manifest field the plan's recorder contract names
	// (§3.1 item 4): binary commit, model, flags.
	if !strings.Contains(m.Args, "--model golden-mock") || !strings.Contains(m.Args, "--no-session") {
		t.Fatalf("manifest.args = %q, want recorded flags", m.Args)
	}
}

func TestGoldenAnthropicBasicRounds(t *testing.T) {
	for round := 1; round <= 2; round++ {
		dir := fmt.Sprintf("round-%d", round)

		var req struct {
			Model  string `json:"model"`
			Stream bool   `json:"stream"`
		}
		if err := json.Unmarshal(goldenFile(t, dir, "request.json"), &req); err != nil {
			t.Fatalf("%s request.json: %v", dir, err)
		}
		if req.Model != "golden-mock" || !req.Stream {
			t.Fatalf("%s request: model=%q stream=%v", dir, req.Model, req.Stream)
		}

		var headers map[string]string
		if err := json.Unmarshal(goldenFile(t, dir, "request.headers.json"), &headers); err != nil {
			t.Fatalf("%s request.headers.json: %v", dir, err)
		}
		if headers["anthropic-version"] != "2023-06-01" || headers["x-api-key"] == "" {
			t.Fatalf("%s headers: anthropic-version=%q x-api-key empty=%v",
				dir, headers["anthropic-version"], headers["x-api-key"] == "")
		}

		var respHeaders struct {
			Status int `json:"status"`
		}
		if err := json.Unmarshal(goldenFile(t, dir, "response.headers.json"), &respHeaders); err != nil {
			t.Fatalf("%s response.headers.json: %v", dir, err)
		}
		if respHeaders.Status != 200 {
			t.Fatalf("%s status = %d", dir, respHeaders.Status)
		}

		sse := goldenFile(t, dir, "response.sse")
		var ledger int
		sc := bufio.NewScanner(bytes.NewReader(goldenFile(t, dir, "response.chunks.jsonl")))
		for sc.Scan() {
			var c struct {
				Bytes int `json:"bytes"`
			}
			if err := json.Unmarshal(sc.Bytes(), &c); err != nil {
				t.Fatalf("%s chunks.jsonl: %v", dir, err)
			}
			ledger += c.Bytes
		}
		if err := sc.Err(); err != nil {
			t.Fatalf("%s chunks.jsonl scan: %v", dir, err)
		}
		if ledger != len(sse) {
			t.Fatalf("%s chunk ledger %d != response.sse bytes %d", dir, ledger, len(sse))
		}

		events := map[string]int{}
		for _, f := range sseFrames(t, sse) {
			events[f[0]]++
		}
		for _, ev := range []string{"message_start", "content_block_delta", "message_delta", "message_stop"} {
			if events[ev] == 0 {
				t.Fatalf("%s missing %s frame", dir, ev)
			}
		}
	}

	// Behavior anchors of the recorded round trip: round 1 ends with a tool
	// call, round 2 ends the turn after the tool result is replayed.
	round1 := string(goldenFile(t, "round-1", "response.sse"))
	for _, anchor := range []string{"content_block_start", "input_json_delta", `"stop_reason":"tool_use"`, "signature_delta"} {
		if !strings.Contains(round1, anchor) {
			t.Fatalf("round-1 missing anchor %q", anchor)
		}
	}
	round2 := string(goldenFile(t, "round-2", "response.sse"))
	if !strings.Contains(round2, `"stop_reason":"end_turn"`) {
		t.Fatal("round-2 missing end_turn anchor")
	}
	toolResult := string(goldenFile(t, "round-2", "request.json"))
	if !strings.Contains(toolResult, `"tool_use_id": "toolu_mock_1"`) {
		t.Fatal("round-2 request must replay the round-1 tool_use id")
	}
}

// TestGoldenAnthropicBasicCrossAnchors locks the three record surfaces to
// each other: the stderr-derived usage.json must equal the usage carried by
// the SSE message_delta frames, and run.stdout.txt must equal the
// concatenation of the text deltas — so a re-record that changes any one
// surface alone cannot pass.
func TestGoldenAnthropicBasicCrossAnchors(t *testing.T) {
	var sumInput, sumOutput, sumThinking int
	var text strings.Builder
	for round := 1; round <= 2; round++ {
		for _, f := range sseFrames(t, goldenFile(t, fmt.Sprintf("round-%d", round), "response.sse")) {
			switch f[0] {
			case "message_delta":
				var fr struct {
					Delta struct {
						StopReason string `json:"stop_reason"`
					} `json:"delta"`
					Usage messageDeltaUsage `json:"usage"`
				}
				if err := json.Unmarshal([]byte(f[1]), &fr); err != nil {
					t.Fatalf("round-%d message_delta: %v", round, err)
				}
				sumInput += fr.Usage.InputTokens
				sumOutput += fr.Usage.OutputTokens
				sumThinking += fr.Usage.OutputTokensDetails.ThinkingTokens
			case "content_block_delta":
				var fr struct {
					Delta struct {
						Type string `json:"type"`
						Text string `json:"text"`
					} `json:"delta"`
				}
				if err := json.Unmarshal([]byte(f[1]), &fr); err != nil {
					t.Fatalf("round-%d content_block_delta: %v", round, err)
				}
				if fr.Delta.Type == "text_delta" {
					text.WriteString(fr.Delta.Text)
				}
			}
		}
	}

	var usage struct {
		SessionCumulative struct {
			Input     int `json:"input"`
			Output    int `json:"output"`
			Reasoning int `json:"reasoning"`
			Total     int `json:"total"`
		} `json:"session_cumulative"`
	}
	if err := json.Unmarshal(goldenFile(t, "usage.json"), &usage); err != nil {
		t.Fatalf("usage.json: %v", err)
	}
	c := usage.SessionCumulative
	if c.Input != sumInput || c.Output != sumOutput || c.Reasoning != sumThinking {
		t.Fatalf("usage.json (in %d / out %d / think %d) != SSE message_delta sums (in %d / out %d / think %d)",
			c.Input, c.Output, c.Reasoning, sumInput, sumOutput, sumThinking)
	}
	if c.Total != c.Input+c.Output {
		t.Fatalf("session total = %d, want in+out = %d", c.Total, c.Input+c.Output)
	}

	stdout := strings.TrimRight(string(goldenFile(t, "run.stdout.txt")), "\r\n")
	if stdout != text.String() {
		t.Fatalf("run.stdout.txt %q != concatenated text deltas %q", stdout, text.String())
	}
}
