// Bounded model checking — machine verification beyond the scenario corpus.
// Ported from core/loop/model_check_wbtest.mbt (frozen baseline).
//
// From the "loaded" initial state, enumerate every action sequence of a fixed
// alphabet (fingerprint-deduped), assert EVERY reachable state has an empty
// asyncSafetyViolations. Scenario tests cover only the races humans think of;
// this covers every reachable race within depth N — bounded model checking
// on a budget.
//
// Two rounds:
//   - full alphabet (21 actions) × depth 3: wide sweep, verifying the
//     reducer's guards;
//   - interruption-related subset (8 actions) × depth 5: targeted deep dive
//     into abort paths.
package loop

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
)

func mcSeed() state.AgentState {
	return state.CreateInitialState(state.InitialStateOptions{
		SystemPrompt:   "你是助手",
		ProviderName:   "demo",
		ModelID:        "demo-1",
		ThinkingLevel:  "off",
		ToolNames:      []string{"read"},
		MaxLlmAttempts: 2,
		LlmTimeoutMs:   120000,
		SessionID:      "s-mc",
		Cwd:            "/tmp",
	})
}

func mcLoaded() state.AgentState {
	s, _ := Reduce(mcSeed(),
		action.PromptInitAction{Data: action.PromptInitData{SystemPrompt: "你是助手"}}, 1)
	s, _ = Reduce(s, action.ModelInitAction{Spec: action.ModelSpec{
		Provider: "demo", ModelID: "demo-1", ThinkingLevel: "off",
		Reasoning: false, Capabilities: action.NoCapabilities, ContextWindow: 1000,
	}}, 2)
	return s
}

func mcToolCall(id string) message.ToolCall {
	return message.ToolCall{ID: id, Name: "read", Arguments: "{}"}
}

func mcToolResult(id string, isError bool) message.ToolResultPart {
	text := "内容"
	if isError {
		text = "失败"
	}
	return message.ToolResultPart{
		ToolCallID: id, ToolName: "read",
		Content: []message.Content{message.TextContent(text)},
		IsError: isError,
	}
}

func mcFailed(kind common.LlmErrorKind) action.AgentAction {
	return action.LlmFailedAction{Data: action.LlmFailedData{Error: kind.Name(), Kind: kind}}
}

// Full alphabet: the guards live in the reducer and unmatched conditions are
// ignored — exactly one of the verification targets (noise injection must not
// break the properties).
func mcAlphabet() []action.AgentAction {
	return []action.AgentAction{
		action.UserMessageAction{Input: action.UserInput{Text: "m"}},
		llmDone([]message.Content{
			message.TextContent("t"),
			message.ToolCallContent(mcToolCall("c1")),
		}, "toolUse", nil),
		llmDone([]message.Content{message.TextContent("done")}, "stop", nil),
		llmDone([]message.Content{message.TextContent("半截")}, "aborted", nil),
		mcFailed(common.KindAborted),
		mcFailed(common.KindTimeout),
		action.LlmGiveupAction{Data: action.LlmFailedData{Error: "net", Kind: common.KindNetwork}},
		action.ToolResultAction{Result: mcToolResult("c1", false)},
		action.ToolResultAction{Result: mcToolResult("c1", true)},
		action.ToolResultAction{Result: mcToolResult("zz", false)},
		action.ToolBatchDoneAction{Count: 1},
		action.AbortRequestAction{},
		action.QueueInputAction{Input: action.QueuedInputAction{Text: "s", Kind: common.Steer}},
		action.QueueInputAction{Input: action.QueuedInputAction{Text: "f", Kind: common.FollowUp}},
		action.TurnStartAction{},
		action.TurnContinueAction{},
		action.CompactRequestAction{Reason: compact.ReasonManual},
		action.StepStartAction{},
		action.AgentRunAction{},
		action.TurnEndAction{},
		action.ToolStartAction{Call: mcToolCall("c1")},
	}
}

// Interruption-related subset: abort / tool closing / queues, targeted.
func mcAbortAlphabet() []action.AgentAction {
	return []action.AgentAction{
		action.UserMessageAction{Input: action.UserInput{Text: "m"}},
		llmDone([]message.Content{
			message.TextContent("t"),
			message.ToolCallContent(mcToolCall("c1")),
		}, "toolUse", nil),
		llmDone([]message.Content{message.TextContent("done")}, "stop", nil),
		action.ToolResultAction{Result: mcToolResult("c1", false)},
		action.ToolBatchDoneAction{Count: 1},
		action.AbortRequestAction{},
		action.QueueInputAction{Input: action.QueuedInputAction{Text: "s", Kind: common.Steer}},
		action.TurnEndAction{},
	}
}

// mcPump is one step consistent with the runtime: reduce + flatten wiring
// commands + immediately recurse Redispatch (effect commands don't run —
// they are the environment, simulated by the alphabet's LlmDone / ToolResult
// etc. host actions). Timestamps +1 per step.
func mcPump(s state.AgentState, act action.AgentAction) state.AgentState {
	now := int64(100)
	current := s
	queue := []action.AgentAction{act}
	for len(queue) > 0 {
		head := queue[0]
		queue = queue[1:]
		now++
		next, cmds := Reduce(current, head, now)
		current = next
		for _, cmd := range FlattenCmds(cmds) {
			if cmd.Kind == CmdRedispatch {
				queue = append(queue, cmd.Action)
			}
		}
	}
	return current
}

// DFS: enumerate every sequence of the remaining depth from state;
// fingerprint-seen states are pruned. Every reachable state must have zero
// violations. Violations are collected (not fatal immediately) with the path
// attached.
func mcDFS(s state.AgentState, alphabet []action.AgentAction, depth int, visited map[string]bool, path []string, failures *[]string) {
	if violations := AsyncSafetyViolations(s); len(violations) > 0 {
		trail := ""
		for _, step := range path {
			trail += step + " → "
		}
		*failures = append(*failures, fmt.Sprintf("路径：%sphase=%s\n    %v",
			trail, s.Phase.Name(), violations))
		return
	}
	if depth == 0 {
		return
	}
	fp := StateFingerprint(s)
	if visited[fp] {
		return
	}
	visited[fp] = true
	for _, act := range alphabet {
		next := mcPump(s, act)
		path = append(path, act.Name())
		mcDFS(next, alphabet, depth-1, visited, path, failures)
		path = path[:len(path)-1]
	}
}

// updateFingerprints regenerates the golden fingerprint files under
// testdata/golden/kernel/ (plan §3.2's kernel corpus; review F5 / deviation 4
// disposition). Normal runs compare byte-for-byte.
var updateFingerprints = flag.Bool("update-fingerprints", false, "rewrite testdata/golden/kernel fingerprint files")

// goldenPath locates the repo-root kernel corpus from the loop package dir.
func goldenPath(name string) string {
	return filepath.Join("..", "..", "..", "testdata", "golden", "kernel", name)
}

func runModelCheck(t *testing.T, corpus string, s state.AgentState, alphabet []action.AgentAction, depth int) {
	t.Helper()
	visited := map[string]bool{}
	var failures []string
	mcDFS(s, alphabet, depth, visited, nil, &failures)
	// Even deduped, the reachable set must be non-trivially covered — a tiny
	// count means the alphabet/seed is broken and the sweep is idling. The
	// floor is a sentinel against idle sweeps (a shrinking reachable space is
	// normal once the kernel guards are tight).
	if len(visited) <= 10 {
		t.Fatalf("only %d states visited — sweep is idling", len(visited))
	}
	for _, failure := range failures {
		t.Logf("MC-FAIL %s", failure)
	}
	if len(failures) != 0 {
		t.Fatalf("%d reachable states violate async safety", len(failures))
	}
	// The visited count is the cheap cross-side anchor (review F5); the full
	// set is the golden corpus.
	t.Logf("visited=%d alphabet=%d depth=%d", len(visited), len(alphabet), depth)
	keys := make([]string, 0, len(visited))
	for k := range visited {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	content := fmt.Sprintf("# Go model-check state fingerprints (sorted, deduped).\n"+
		"# corpus=%s alphabet=%d depth=%d visited=%d\n", corpus, len(alphabet), depth, len(keys)) +
		strings.Join(keys, "\n") + "\n"
	if *updateFingerprints {
		if err := os.MkdirAll(filepath.Dir(goldenPath(corpus+".txt")), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(goldenPath(corpus+".txt"), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		return
	}
	want, err := os.ReadFile(goldenPath(corpus + ".txt"))
	if err != nil {
		t.Fatalf("golden fingerprints missing (run go test -update-fingerprints): %v", err)
	}
	if string(want) != content {
		t.Fatalf("fingerprint set drift in %s: regenerate with go test -update-fingerprints "+
			"and diff before accepting", corpus)
	}
}

func TestModelCheckFullAlphabetDepth3(t *testing.T) {
	runModelCheck(t, "modelcheck-depth3-full", mcLoaded(), mcAlphabet(), 3)
}

func TestModelCheckAbortSubsetDepth5(t *testing.T) {
	runModelCheck(t, "modelcheck-depth5-abort", mcLoaded(), mcAbortAlphabet(), 5)
}
