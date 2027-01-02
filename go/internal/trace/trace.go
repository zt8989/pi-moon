// Package trace ports core/trace: the execution-history tree, "git log"
// style — one node per attempt, parent links, and a tip pointing at the last
// successfully closed node.
//
// The rule that matters most: error nodes never advance the tip. Later
// attempts sit beside the failure, order = chronology — which is why a retry
// (with all its failures) stays inside one step container and the tree never
// grows a fork.
//
// Pure functions: no IO, no clock reads (now is passed in). The same action
// sequence with the same now always produces the same tree.
//
// MoonBit spec: core/trace/trace.mbt (frozen baseline). The lazygit-style
// row rendering is ported as-is; truncation cuts by rune (registered
// appendix C improvement over UTF-16 units).
package trace

import (
	"fmt"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/message"
)

// NodeKind splits into two families:
//   - conversation family (user / llm.* / tool.* / error / stop) — advances
//     the tip; these are "things that happened";
//   - context family (prompt.* / model.*) — never advances the tip; these are
//     "what the model got to look at".
type NodeKind string

const (
	KindUser           NodeKind = "user"
	KindTurnStart      NodeKind = "turn.start"
	KindTurnEnd        NodeKind = "turn.end"
	KindStepStart      NodeKind = "step.start"
	KindStepEnd        NodeKind = "step.end"
	KindLlmResult      NodeKind = "llm.result"
	KindToolCall       NodeKind = "tool.call"
	KindToolResult     NodeKind = "tool.result"
	KindError          NodeKind = "error"
	KindStop           NodeKind = "stop"
	KindCompact        NodeKind = "compact"
	KindPromptBase     NodeKind = "prompt.base"
	KindPromptTools    NodeKind = "prompt.tools"
	KindPromptSegment  NodeKind = "prompt.segment"
	KindPromptSkills   NodeKind = "prompt.skills"
	KindModelInit      NodeKind = "model.init"
	KindModelChanged   NodeKind = "model.changed"
	KindExtensionEvent NodeKind = "extension.event"
)

// NodeStatus: "closed" is the pivotal concept — only closed nodes advance
// the tip. Containers start pending (they don't advance; they ARE the
// "starting" event); they get marked ok, or grow an error child — neither
// advances the tip directly. What advances it is the result / user / stop
// children inside.
type NodeStatus string

const (
	StatusPending NodeStatus = "pending"
	StatusOk      NodeStatus = "ok"
	StatusErrored NodeStatus = "error"
	StatusAborted NodeStatus = "aborted"
)

// Node is one tree entry.
type Node struct {
	// ID is the reducer's monotonically increasing integer as a string ("n7").
	ID string
	// ParentID is empty for the root — it is the tip at the moment of
	// initiation, never inherited.
	ParentID  string
	Kind      NodeKind
	Status    NodeStatus
	Label     string
	Detail    string
	HasDetail bool
	// Meta keeps insertion order (pairs).
	Meta []MetaPair
	// MessageValue is the conversation message this node produced (only
	// nodes that "produce a message" carry one).
	MessageValue message.Message
	HasMessage   bool
	CreatedAt    int64
	// EndedAt: empty when still open; CreatedAt−EndedAt gives duration.
	EndedAt    int64
	HasEndedAt bool
}

// MetaPair is one key/value entry of node meta.
type MetaPair struct {
	Key   string
	Value string
}

// Tree is a flat node table plus insertion order and the tip. Append returns
// a new tree; old trees stay usable (persistent discipline: nodes maps are
// copied on write, never mutated in place).
type Tree struct {
	Nodes     map[string]Node
	Order     []string
	TipID     string
	NextSeq   int
	SessionID string
}

// NewTree creates an empty tree for a session.
func NewTree(sessionID string) Tree {
	return Tree{
		Nodes:     map[string]Node{},
		Order:     nil,
		NextSeq:   1,
		SessionID: sessionID,
	}
}

// AdvancesTip: only these kinds advance, and only when closed. Containers
// (turn.* / step.start) never advance — they open a span; the closing point
// is the result / error / turn.end child inside. This rule is the very
// reason "a retry's output sits beside its failure, all inside one container".
func AdvancesTip(node Node) bool {
	closed := node.Status == StatusOk || node.Status == StatusAborted
	advancing := false
	switch node.Kind {
	case KindUser, KindTurnEnd, KindLlmResult, KindToolResult, KindStop, KindCompact:
		advancing = true
	}
	return closed && advancing
}

func cloneTree(tree Tree) Tree {
	return tree.CloneShallow()
}

// CloneShallow copies the tree's nodes map and order slice, sharing node
// payloads (treated as immutable). Transitions use it for copy-on-write so
// older trees stay valid snapshots.
func (t Tree) CloneShallow() Tree {
	nodes := make(map[string]Node, len(t.Nodes)+1)
	for k, v := range t.Nodes {
		nodes[k] = v
	}
	order := make([]string, len(t.Order), len(t.Order)+1)
	copy(order, t.Order)
	t.Nodes = nodes
	t.Order = order
	return t
}

// AppendOption carries the optional fields of AppendNode.
type AppendOption func(*Node)

// WithDetail sets the node's long text.
func WithDetail(detail string) AppendOption {
	return func(n *Node) { n.Detail = detail; n.HasDetail = true }
}

// WithMeta sets the node's meta pairs.
func WithMeta(meta []MetaPair) AppendOption {
	return func(n *Node) { n.Meta = meta }
}

func WithMessage(m message.Message) AppendOption {
	return func(n *Node) { n.HasMessage = true; n.MessageValue = m }
}

// WithEndedAt marks the node closed at now.
func WithEndedAt(now int64) AppendOption {
	return func(n *Node) { n.EndedAt = now; n.HasEndedAt = true }
}

// Append builds a node under parentID (empty = root: it is the tip at
// initiation) and returns the new tree plus the node.
func Append(tree Tree, parentID string, kind NodeKind, status NodeStatus, label string, now int64, opts ...AppendOption) (Tree, Node) {
	next := cloneTree(tree)
	seq := next.NextSeq
	id := fmt.Sprintf("n%d", seq)
	node := Node{
		ID:        id,
		ParentID:  parentID,
		Kind:      kind,
		Status:    status,
		Label:     label,
		Meta:      nil,
		CreatedAt: now,
	}
	for _, opt := range opts {
		opt(&node)
	}
	next.Nodes[id] = node
	next.Order = append(next.Order, id)
	next.NextSeq = seq + 1
	if AdvancesTip(node) {
		next.TipID = id
	}
	return next, node
}

// PatchOption carries the optional fields of Patch.
type PatchOption func(*Node)

// PatchStatus overwrites the status.
func PatchStatus(status NodeStatus) PatchOption { return func(n *Node) { n.Status = status } }

// PatchLabel overwrites the label.
func PatchLabel(label string) PatchOption { return func(n *Node) { n.Label = label } }

// PatchDetail overwrites the detail.
func PatchDetail(detail string) PatchOption {
	return func(n *Node) { n.Detail = detail; n.HasDetail = true }
}

// PatchMeta overwrites the meta pairs.
func PatchMeta(meta []MetaPair) PatchOption { return func(n *Node) { n.Meta = meta } }

// PatchEndedAt sets the close time.
func PatchEndedAt(now int64) PatchOption {
	return func(n *Node) { n.EndedAt = now; n.HasEndedAt = true }
}

// Patch updates a node in place-ish (returns a new tree). Unknown ids return
// the tree unchanged. Closing an attempt (pending → ok) does NOT advance the
// tip: it only marks the container done; the tip is advanced by its
// result / user / stop children.
func Patch(tree Tree, id string, opts ...PatchOption) Tree {
	if _, ok := tree.Nodes[id]; !ok {
		return tree
	}
	next := cloneTree(tree)
	node := next.Nodes[id]
	for _, opt := range opts {
		opt(&node)
	}
	next.Nodes[id] = node
	if AdvancesTip(node) {
		next.TipID = id
	}
	return next
}

// Restore re-adds a node from JSONL replay keeping its original id (Append
// would renumber). Re-restoring the same id overwrites; seq only pushes
// NextSeq.
func Restore(tree Tree, node Node, seq int) Tree {
	next := cloneTree(tree)
	if _, exists := next.Nodes[node.ID]; !exists {
		next.Order = append(next.Order, node.ID)
	}
	next.Nodes[node.ID] = node
	if seq >= next.NextSeq {
		next.NextSeq = seq + 1
	}
	return next
}

// RecomputeTip walks insertion order and takes the last closed, tip-advancing
// node. Normal operation advances the tip at Append time; replay may see a
// node first as pending, closed later by a patch — so replay recomputes once
// at the end.
func RecomputeTip(tree Tree) Tree {
	tip := ""
	for _, id := range tree.Order {
		if node, ok := tree.Nodes[id]; ok && AdvancesTip(node) {
			tip = id
		}
	}
	tree.TipID = tip
	return tree
}

// NodeSeq parses "n12" → 12; unparsable ids yield 0 (bad ids never crash a
// replay).
func NodeSeq(id string) int {
	// MoonBit parses digits from index 1 when the "n" prefix is present,
	// from index 0 otherwise — a pure-digit id keeps its value (F8).
	digits := id
	if strings.HasPrefix(id, "n") {
		digits = id[1:]
	}
	value := 0
	for _, r := range digits {
		if r < '0' || r > '9' {
			break
		}
		value = value*10 + int(r-'0')
	}
	return value
}

// Get returns the node by id.
func Get(tree Tree, id string) (Node, bool) {
	node, ok := tree.Nodes[id]
	return node, ok
}

// ChildrenOf returns the node's children in insertion order. Scans Order —
// O(N); do not call it repeatedly inside loops.
func ChildrenOf(tree Tree, id string) []Node {
	var children []Node
	for _, childID := range tree.Order {
		if node, ok := tree.Nodes[childID]; ok && node.ParentID == id {
			children = append(children, node)
		}
	}
	return children
}

// PathTo is the ancestor chain from root to id (inclusive).
func PathTo(tree Tree, id string) []Node {
	var chain []Node
	cursor := id
	for cursor != "" {
		node, ok := tree.Nodes[cursor]
		if !ok {
			break
		}
		chain = append([]Node{node}, chain...)
		cursor = node.ParentID
	}
	return chain
}

// HeadPath is the root-to-tip line ("git log HEAD").
func HeadPath(tree Tree) []Node {
	if tree.TipID == "" {
		return nil
	}
	return PathTo(tree, tree.TipID)
}

// Stats is the tree's size summary.
type Stats struct {
	Turns      int
	Steps      int
	ToolCalls  int
	Errors     int
	Retries    int
	DurationMs int64
}

// StatsOf counts openings of turn.start / step.start, not closures: a turn
// still running already counts — turn.end only fires after the loop went
// idle, and waiting for it would undercount the header for the whole round.
//
// Retry accounting: inside one step container, each error child is one failed
// attempt; when the container closed ok, all of them count as retries; when
// it closed errored/aborted, the last error is the give-up itself and does
// not count.
func StatsOf(tree Tree) Stats {
	var stats Stats
	errorsByParent := map[string]int{}
	for _, id := range tree.Order {
		node, ok := tree.Nodes[id]
		if !ok {
			continue
		}
		switch node.Kind {
		case KindTurnStart:
			stats.Turns++
		case KindStepStart:
			stats.Steps++
		case KindToolResult:
			stats.ToolCalls++
		case KindError:
			stats.Errors++
			if node.ParentID != "" {
				errorsByParent[node.ParentID]++
			}
		}
		if node.HasEndedAt {
			stats.DurationMs += node.EndedAt - node.CreatedAt
		}
	}
	if stats.Steps > 0 {
		for _, id := range tree.Order {
			node, ok := tree.Nodes[id]
			if !ok || node.Kind != KindStepStart {
				continue
			}
			failed := errorsByParent[id]
			if failed <= 0 {
				continue
			}
			if node.Status == StatusOk {
				stats.Retries += failed
			} else {
				stats.Retries += failed - 1
			}
		}
	}
	return stats
}

// MetaGet reads one meta value (second return false when absent).
func MetaGet(node Node, key string) (string, bool) {
	for _, pair := range node.Meta {
		if pair.Key == key {
			return pair.Value, true
		}
	}
	return "", false
}

// Row is one rendered tree line.
type Row struct {
	Node   Node
	Prefix string // rail + node symbol, plain text
	Text   string // prefix + id + kind + label + duration + meta, truncated to max_width
}

func opensScope(kind NodeKind) bool {
	return kind == KindTurnStart || kind == KindStepStart
}

func closesScope(kind NodeKind) bool {
	return kind == KindTurnEnd || kind == KindStepEnd
}

const (
	railStr   = "│  "
	dotStr    = "○  "
	cornerStr = "└─ "
)

func railPrefix(depth int) string {
	return strings.Repeat(railStr, depth)
}

func truncateRunes(text string, width int) string {
	if width <= 0 {
		return text
	}
	runes := []rune(text)
	if len(runes) <= width {
		return text
	}
	keep := width - 1
	if keep < 0 {
		keep = 0
	}
	return string(runes[:keep]) + "…"
}

func metaSuffix(node Node) string {
	if len(node.Meta) == 0 {
		return ""
	}
	var parts []string
	for _, pair := range node.Meta {
		parts = append(parts, pair.Key+"="+pair.Value)
	}
	return " (" + strings.Join(parts, ", ") + ")"
}

// Rows lays the tree out line by line, lazygit --graph style:
//
//	○  n1 user: 查两个
//	○  n2 turn.start: 回合 1
//	│  ○  n3 step.start: 第 1 步
//	│  │  ○  n4 llm.result: 并行 [调用 bash] [调用 bash]
//	│  └─ n7 step.end: 第 1 步结束（2 个工具调用）
//	└─ n8 turn.end: 回合 1 结束：模型说完了
//
// Indentation comes only from containers (turn.start / step.start give all
// descendants one level). Not parent-based indentation: the chain is a
// straight line, and parent-based indent would put round 10 ten levels deep.
//
// Implementation: scan in Order (= chronology) keeping a scope stack — a
// container's closing moment is event-driven, the tree alone does not tell.
// Four closing rules:
//
//	turn.end / step.end → close the parent_id scope (closing point renders in
//	                      its container's column)
//	turn.start          → clear (turns don't nest)
//	step.start          → close an already-open step first
//	user (queued≠steer) → clear the whole stack (a fresh user line = new round
//	                      starts at root level)
func Rows(tree Tree, maxWidth int) []Row {
	rows := []Row{}
	if len(tree.Order) == 0 {
		return rows
	}
	type scope struct {
		id   string
		kind NodeKind
	}
	var stack []scope

	closeScope := func(id string) {
		if id == "" {
			return
		}
		for at, s := range stack {
			if s.id == id {
				stack = stack[:at]
				return
			}
		}
	}

	for _, id := range tree.Order {
		node, ok := tree.Nodes[id]
		if !ok {
			continue
		}
		// Close first (table above), then draw the line.
		switch node.Kind {
		case KindTurnEnd, KindStepEnd:
			closeScope(node.ParentID)
		case KindTurnStart:
			stack = stack[:0]
		case KindStepStart:
			for at, s := range stack {
				if s.kind == KindStepStart {
					stack = stack[:at]
					break
				}
			}
		case KindUser:
			if queued, _ := MetaGet(node, "queued"); queued != "steer" {
				stack = stack[:0]
			}
		}

		marker := dotStr
		if closesScope(node.Kind) {
			marker = cornerStr
		}
		prefix := railPrefix(len(stack)) + marker
		elapsed := ""
		if node.HasEndedAt {
			elapsed = " " + FormatDuration(node.EndedAt-node.CreatedAt)
		}
		head := prefix + node.ID + " " + string(node.Kind) + ": " + node.Label + elapsed + metaSuffix(node)
		rows = append(rows, Row{Node: node, Prefix: prefix, Text: truncateRunes(head, maxWidth)})
		if opensScope(node.Kind) {
			stack = append(stack, scope{id: node.ID, kind: node.Kind})
		}
	}
	return rows
}

// RenderTree renders the tree as a multi-line string.
func RenderTree(tree Tree, maxWidth int) string {
	rows := Rows(tree, maxWidth)
	if len(rows) == 0 {
		return "（轨迹为空）"
	}
	lines := make([]string, len(rows))
	for i, row := range rows {
		lines[i] = row.Text
	}
	return strings.Join(lines, "\n")
}

// FormatDuration renders milliseconds (900 → "900ms", 1500 → "1.5s", 75000 → "1m15s").
func FormatDuration(ms int64) string {
	if ms < 1000 {
		return fmt.Sprintf("%dms", ms)
	}
	if ms < 60000 {
		tenths := (ms*10 + 500) / 1000
		whole := tenths / 10
		frac := tenths % 10
		return fmt.Sprintf("%d.%ds", whole, frac)
	}
	minutes := ms / 60000
	seconds := ms % 60000 / 1000
	padded := fmt.Sprintf("%d", seconds)
	if seconds < 10 {
		padded = "0" + padded
	}
	return fmt.Sprintf("%dm%s", minutes, padded+"s")
}
