// Trace tree model tests: tip rules, append/patch/recompute, stats,
// rendering. Ported from core/trace/trace_wbtest.mbt's semantics (frozen
// baseline) — the assertions the kernel relies on.
package trace

import (
	"strings"
	"testing"
)

func sampleTree() Tree {
	tree := NewTree("s")
	tree, _ = Append(tree, "", KindUser, StatusOk, "查两个", 10, WithEndedAt(12))
	tree, turn := Append(tree, tree.TipID, KindTurnStart, StatusPending, "回合 1", 13)
	tree, step := Append(tree, turn.ID, KindStepStart, StatusPending, "第 1 步", 14)
	tree, _ = Append(tree, step.ID, KindLlmResult, StatusOk, "回答", 15, WithEndedAt(20))
	tree, _ = Append(tree, step.ID, KindError, StatusErrored, "超时", 16, WithEndedAt(18))
	tree, _ = Append(tree, turn.ID, KindStepEnd, StatusOk, "第 1 步结束（0 个工具调用）", 21, WithEndedAt(22))
	tree, _ = Append(tree, turn.ID, KindTurnEnd, StatusOk, "回合 1 结束：模型说完了", 23, WithEndedAt(24))
	return tree
}

// Only closed conversation-family nodes advance the tip; the LlmResult is the
// last one (the turn.end after it closes on top).
func TestTipRules(t *testing.T) {
	tree := sampleTree()
	// tip = the last closed advancing node = the turn.end.
	if tree.TipID == "" {
		t.Fatal("tip should be set")
	}
	node := tree.Nodes[tree.TipID]
	if node.Kind != KindTurnEnd {
		t.Fatalf("tip kind = %v", node.Kind)
	}
	// Error nodes never advance: append an error at tip and the tip stays.
	before := tree.TipID
	tree, _ = Append(tree, before, KindError, StatusErrored, "失败", 30)
	if tree.TipID != before {
		t.Fatal("error must not advance the tip")
	}
	// Containers never advance either.
	tree, turn := Append(tree, before, KindTurnStart, StatusPending, "回合 2", 31)
	if tree.TipID != before {
		t.Fatal("turn.start must not advance the tip")
	}
	// A user line does.
	tree, _ = Append(tree, turn.ID, KindUser, StatusOk, "新话", 32)
	if tree.TipID == before {
		t.Fatal("user must advance the tip")
	}
}

// Patch closes a container without advancing the tip; a closed advancing node
// patched to ok DOES advance (compact's pending → ok).
func TestPatchRules(t *testing.T) {
	tree := NewTree("s")
	tree, compactNode := Append(tree, "", KindCompact, StatusPending, "手动", 1)
	if tree.TipID != "" {
		t.Fatal("pending compact must not advance the tip")
	}
	tree = Patch(tree, compactNode.ID, PatchStatus(StatusOk), PatchEndedAt(5))
	if tree.TipID != compactNode.ID {
		t.Fatal("ok compact must advance the tip")
	}
	// Unknown id: unchanged.
	if Patch(tree, "n999", PatchStatus(StatusErrored)).TipID != tree.TipID {
		t.Fatal("unknown patch must not move the tip")
	}
}

// RecomputeTip walks insertion order (replay: nodes may close via patch).
func TestRecomputeTip(t *testing.T) {
	tree := sampleTree()
	tree.TipID = ""
	tree = RecomputeTip(tree)
	if node := tree.Nodes[tree.TipID]; node.Kind != KindTurnEnd {
		t.Fatalf("recomputed tip = %v", node.Kind)
	}
}

func TestNodeSeq(t *testing.T) {
	if NodeSeq("n12") != 12 || NodeSeq("n1") != 1 || NodeSeq("") != 0 || NodeSeq("x9") != 0 {
		t.Fatal("node seq parse")
	}
}

func TestChildrenAndPath(t *testing.T) {
	tree := sampleTree()
	var turnID, stepID string
	for _, id := range tree.Order {
		switch tree.Nodes[id].Kind {
		case KindTurnStart:
			turnID = id
		case KindStepStart:
			stepID = id
		}
	}
	children := ChildrenOf(tree, turnID)
	// step.start / step.end / turn.end all hang under the turn container.
	if len(children) != 3 {
		t.Fatalf("children of turn = %d", len(children))
	}
	path := PathTo(tree, stepID)
	// user → turn.start → step.start: the root-to-step line.
	if len(path) != 3 || path[0].Kind != KindUser || path[1].Kind != KindTurnStart || path[2].Kind != KindStepStart {
		t.Fatalf("path = %d", len(path))
	}
	if head := HeadPath(tree); len(head) == 0 || head[len(head)-1].ID != tree.TipID {
		t.Fatal("head path should end at the tip")
	}
}

// Stats count openings; retries = per-step error children (all of them when
// the step closed ok, minus the give-up when it closed errored).
func TestStats(t *testing.T) {
	// ok-closed step with one error child → 1 retry.
	tree := NewTree("s")
	tree, _ = Append(tree, "", KindUser, StatusOk, "问", 1, WithEndedAt(2))
	tree, turn := Append(tree, tree.TipID, KindTurnStart, StatusPending, "回合 1", 3)
	tree, step := Append(tree, turn.ID, KindStepStart, StatusPending, "第 1 步", 4)
	tree, _ = Append(tree, step.ID, KindError, StatusErrored, "超时", 5, WithEndedAt(6))
	tree, _ = Append(tree, step.ID, KindLlmResult, StatusOk, "答", 7, WithEndedAt(8))
	// close_llm_success patches the step container itself to ok (the retry
	// accounting reads the container's final status).
	tree = Patch(tree, step.ID, PatchStatus(StatusOk), PatchEndedAt(8))
	tree, _ = Append(tree, step.ID, KindStepEnd, StatusOk, "第 1 步结束", 9, WithEndedAt(10))
	tree, _ = Append(tree, turn.ID, KindTurnEnd, StatusOk, "回合 1 结束", 11, WithEndedAt(12))
	stats := StatsOf(tree)
	if stats.Turns != 1 || stats.Steps != 1 || stats.Errors != 1 || stats.Retries != 1 {
		t.Fatalf("stats = %+v", stats)
	}
	// Errored-closed step with one error child → the error IS the give-up: 0
	// retries.
	tree2 := NewTree("s")
	tree2, _ = Append(tree2, "", KindUser, StatusOk, "问", 1, WithEndedAt(2))
	tree2, turn2 := Append(tree2, tree2.TipID, KindTurnStart, StatusPending, "回合 1", 3)
	tree2, step2 := Append(tree2, turn2.ID, KindStepStart, StatusPending, "第 1 步", 4)
	tree2, _ = Append(tree2, step2.ID, KindError, StatusErrored, "鉴权失败", 5, WithEndedAt(6))
	tree2, _ = Append(tree2, step2.ID, KindStepEnd, StatusErrored, "第 1 步结束", 7, WithEndedAt(8))
	stats2 := StatsOf(tree2)
	if stats2.Retries != 0 || stats2.Errors != 1 {
		t.Fatalf("stats2 = %+v", stats2)
	}
}

func TestRenderTreeContainsRows(t *testing.T) {
	tree := sampleTree()
	rendered := RenderTree(tree, 0)
	if !strings.Contains(rendered, "user: 查两个") ||
		!strings.Contains(rendered, "turn.start: 回合 1") ||
		!strings.Contains(rendered, "turn.end: 回合 1 结束：模型说完了") {
		t.Fatalf("rendered =\n%s", rendered)
	}
	// Empty tree renders the placeholder.
	if RenderTree(NewTree("s"), 0) != "（轨迹为空）" {
		t.Fatal("empty tree placeholder")
	}
	// meta rides at the end of the row.
	tree, _ = Append(sampleTree(), tree.TipID, KindStop, StatusOk, "停", 40,
		WithMeta([]MetaPair{{Key: "kind", Value: "aborted"}}), WithEndedAt(41))
	if !strings.Contains(RenderTree(tree, 0), "kind=aborted") {
		t.Fatal("meta suffix missing")
	}
}

func TestFormatDuration(t *testing.T) {
	if FormatDuration(900) != "900ms" || FormatDuration(1500) != "1.5s" || FormatDuration(75000) != "1m15s" {
		t.Fatalf("duration: %s %s %s", FormatDuration(900), FormatDuration(1500), FormatDuration(75000))
	}
}

func TestMetaGet(t *testing.T) {
	tree := NewTree("s")
	tree, node := Append(tree, "", KindUser, StatusOk, "x", 1,
		WithMeta([]MetaPair{{Key: "queued", Value: "steer"}}))
	if v, ok := MetaGet(node, "queued"); !ok || v != "steer" {
		t.Fatalf("meta = %v", node.Meta)
	}
	if _, ok := MetaGet(node, "absent"); ok {
		t.Fatal("absent meta should miss")
	}
}
