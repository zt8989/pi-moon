// Package compact ports the pure core of core/compact: token estimation,
// cut-point planning, threshold judgement and the summary-message markers.
//
// Why the cut-point algorithm follows pi: the rules were paid for in
// incidents — never cut on a toolResult (the message sequence would turn
// illegal and the provider rejects the request), cut-mid-turn gets a
// turn-prefix summary, accumulate backwards past keep_recent_tokens and stop
// at the nearest legal cut point. Inventing another scheme produces "the
// model has no idea what's going on after compaction" — nearly impossible to
// attribute.
//
// Deciding WHETHER to compact lives in internal/loop (compact_ops); the real
// summarization request (prompts + effect) lands with the compact phase —
// phase 2 keeps the RunCompact effect contract and its reducer semantics.
//
// MoonBit spec: core/compact/compact.mbt pure half (frozen baseline).
package compact

import (
	"encoding/json"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/message"
)

// Settings mirrors pi's `compaction` section (both sides share settings.json).
type Settings struct {
	Enabled bool
	// ReserveTokens is the margin left for future output: usage past
	// window − reserve means it's time.
	ReserveTokens int
	// KeepRecentTokens is how much recent context survives compaction.
	KeepRecentTokens int
}

// DefaultSettings is pi's DEFAULT_COMPACTION_SETTINGS.
func DefaultSettings() Settings {
	return Settings{Enabled: true, ReserveTokens: 16384, KeepRecentTokens: 20000}
}

// EffectiveSettings clamps the settings to the current model's window.
//
// Clamping is mandatory: the test is tokens > window − reserve, and pi's
// default reserve is 16384, aimed at windows of 64k+. With a 1000 window the
// threshold goes negative and EVERY call would judge "compact now" —
// compounding cost and shredding the conversation.
//
//   - reserve ≤ 20% of the window;
//   - keepRecent ≤ 50% of the window (the kept part must fit, otherwise
//     "compacted but still over" deadlocks).
//
// A window of 0 (unknown) leaves the configured values untouched.
func EffectiveSettings(settings Settings, contextWindow int) Settings {
	if contextWindow <= 0 {
		return settings
	}
	settings.ReserveTokens = minInt(settings.ReserveTokens, contextWindow*20/100)
	settings.KeepRecentTokens = minInt(settings.KeepRecentTokens, contextWindow*50/100)
	return settings
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}

// estimatedImageChars: how many characters one image counts as (pi's
// ESTIMATED_IMAGE_CHARS).
const estimatedImageChars = 4800

func contentChars(blocks []message.Content) int {
	chars := 0
	for _, block := range blocks {
		switch block.Kind {
		case message.ContentText:
			chars += len([]rune(block.Text))
		case message.ContentImage:
			chars += estimatedImageChars
		}
	}
	return chars
}

func assistantChars(blocks []message.Content) int {
	chars := 0
	for _, block := range blocks {
		switch block.Kind {
		case message.ContentText, message.ContentThinking:
			chars += len([]rune(block.Text))
		case message.ContentToolCall:
			chars += len([]rune(block.Call.Name)) + len([]rune(block.Call.Arguments))
		case message.ContentImage:
			chars += estimatedImageChars
		}
	}
	return chars
}

func systemChars(part *message.SystemPart) int {
	chars := len([]rune(part.Content))
	for _, section := range part.Sections {
		chars += len([]rune(section.Key)) + len([]rune(section.Value))
	}
	return chars
}

// EstimateTokens estimates one message's tokens: chars/4 rounded up
// (conservative overestimate, same as pi). A different estimate shifts the
// cut point away from pi's — and a one-message shift changes what history the
// model sees after compaction.
func EstimateTokens(m message.Message) int {
	var chars int
	switch m.Kind {
	case message.KindUser:
		chars = contentChars(m.User.Content)
	case message.KindAssistant:
		chars = assistantChars(m.Assistant.Content)
	case message.KindToolResult:
		chars = contentChars(m.Result.Content)
	case message.KindSystem:
		chars = systemChars(m.System)
	}
	return (chars + 3) / 4
}

// EstimateMessagesTokens sums the estimate over a history.
func EstimateMessagesTokens(messages []message.Message) int {
	total := 0
	for _, m := range messages {
		total += EstimateTokens(m)
	}
	return total
}

// LastContextTokens is the context footprint of the last USABLE call; second
// return false when there is none. Three filters copied from pi's
// getAssistantUsage: tokens>0, not aborted, not error (an interrupted/failed
// round's usage describes a request that never finished — using it to compute
// occupancy gives the wrong number).
func LastContextTokens(messages []message.Message) (int, bool) {
	for i := len(messages) - 1; i >= 0; i-- {
		m := messages[i]
		if m.Kind != message.KindAssistant {
			continue
		}
		part := m.Assistant
		usable := part.StopReason != "aborted" && part.StopReason != "error"
		if !usable || part.Usage == nil {
			continue
		}
		total := part.Usage.Total
		if total <= 0 {
			total = part.Usage.Input + part.Usage.Output
		}
		if total > 0 {
			return int(total), true
		}
	}
	return 0, false
}

// CompactReason: why this compaction was triggered. Three paths, same
// semantics as pi's _checkCompaction.
type CompactReason int

const (
	// ReasonManual: the user ran /compact; thresholds don't apply.
	ReasonManual CompactReason = iota
	// ReasonThreshold: usage past window − reserve.
	ReasonThreshold
	// ReasonOverflow: the provider reported a context overflow (including
	// "silent overflow").
	ReasonOverflow
)

func (r CompactReason) Name() string {
	switch r {
	case ReasonManual:
		return "manual"
	case ReasonThreshold:
		return "threshold"
	default:
		return "overflow"
	}
}

// Text is the short word shared by node labels and UI hints (one wording,
// two consumers).
func (r CompactReason) Text() string {
	switch r {
	case ReasonManual:
		return "手动"
	case ReasonThreshold:
		return "超阈值"
	default:
		return "provider 报溢出"
	}
}

// ShouldCompact is the threshold test.
func ShouldCompact(contextTokens, contextWindow int, settings Settings) bool {
	if !settings.Enabled {
		return false
	}
	return contextTokens > contextWindow-settings.ReserveTokens
}

// CutPlan is the computed plan: which prefix gets summarized, which suffix
// survives.
type CutPlan struct {
	// Summarized is the history the summary replaces (it goes away).
	Summarized []message.Message
	// TurnPrefix is the head of the split turn (summarized separately).
	TurnPrefix []message.Message
	// Kept is the surviving tail (starting at the cut point).
	Kept []message.Message
	// IsSplitTurn: the cut landed mid-turn (so there is a turn prefix).
	IsSplitTurn bool
	// TokensBefore is the estimated size before compaction.
	TokensBefore int
}

func isCutPoint(m message.Message) bool {
	return m.Kind == message.KindUser || m.Kind == message.KindAssistant
}

func isTurnStart(m message.Message) bool { return m.Kind == message.KindUser }

func copyRange(items []message.Message, start, end int) []message.Message {
	out := make([]message.Message, 0, end-start)
	for i := start; i < end; i++ {
		out = append(out, items[i])
	}
	return out
}

func firstPointAtOrAfter(points []int, index int) int {
	for _, point := range points {
		if point >= index {
			return point
		}
	}
	return points[len(points)-1]
}

// PlanCut keeps roughly keepRecentTokens of recent history and hands the
// prefix to the summary.
//
// Algorithm (pi's findCutPoint, degenerated to the message sequence): walk
// newest → oldest accumulating estimated size; once the budget fills, stop at
// the nearest legal cut point. Never stop on a toolResult — it is not a legal
// cut point.
//
// nil return: nothing worth compacting (too few messages / no cut point /
// would orphan a toolResult).
func PlanCut(messages []message.Message, keepRecentTokens int) *CutPlan {
	count := len(messages)
	if count == 0 {
		return nil
	}
	var points []int
	for index := 0; index < count; index++ {
		if isCutPoint(messages[index]) {
			points = append(points, index)
		}
	}
	if len(points) == 0 {
		return nil
	}
	// Default: keep from the first legal cut point on.
	cutIndex := points[0]
	accumulated := 0
	for index := count - 1; index >= 0; index-- {
		tokens := EstimateTokens(messages[index])
		if tokens > 0 {
			accumulated += tokens
			if accumulated >= keepRecentTokens {
				cutIndex = firstPointAtOrAfter(points, index)
				break
			}
		}
	}
	startsTurn := isTurnStart(messages[cutIndex])
	turnStart := -1
	if !startsTurn {
		for cursor := cutIndex; cursor >= 0; cursor-- {
			if isTurnStart(messages[cursor]) {
				turnStart = cursor
				break
			}
		}
	}
	isSplitTurn := !startsTurn && turnStart >= 0
	historyEnd := cutIndex
	if isSplitTurn {
		historyEnd = turnStart
	}
	// Nothing to summarize (the whole conversation fits in the keep window):
	// compacting would change nothing and cost one summary call.
	if historyEnd <= 0 {
		return nil
	}
	kept := copyRange(messages, cutIndex, count)
	// A summary must not orphan a toolResult: its toolCall was already
	// summarized away.
	if len(kept) > 0 && kept[0].Kind == message.KindToolResult {
		return nil
	}
	summarized := copyRange(messages, 0, historyEnd)
	var turnPrefix []message.Message
	if isSplitTurn {
		turnPrefix = copyRange(messages, turnStart, cutIndex)
	}
	// The summarized span must contain actual conversation; otherwise (e.g.
	// the first message is a mid-history system declaration) the summary
	// would be empty: no shrinkage, one wasted call.
	if !hasConversation(summarized) && !hasConversation(turnPrefix) {
		return nil
	}
	return &CutPlan{
		Summarized:   summarized,
		TurnPrefix:   turnPrefix,
		Kept:         kept,
		IsSplitTurn:  isSplitTurn,
		TokensBefore: EstimateMessagesTokens(messages),
	}
}

func hasConversation(messages []message.Message) bool {
	for _, m := range messages {
		if m.Kind == message.KindUser || m.Kind == message.KindAssistant {
			return true
		}
	}
	return false
}

// SummaryPrefix is the summary wrapper marker's head (verbatim pi: downstream
// recognizes "this is the compaction point" by it).
const SummaryPrefix = "The conversation history before this point was compacted into the following summary:\n\n<summary>\n"

// SummarySuffix is the wrapper marker's tail.
const SummarySuffix = "\n</summary>"

// BuildSummaryMessage assembles the summary message.
//
// One message, not a state.summary field: the conversation history has a
// single source of truth — the next request is exactly `messages`. A separate
// field would need synchronized updates in request-assembly, persistence and
// replay, three implicit "don't forget the summary" contracts.
func BuildSummaryMessage(summary string, tokensBefore int, timestamp int64) message.Message {
	return message.UserMsg(&message.UserPart{
		Content:           []message.Content{message.TextContent(SummaryPrefix + summary + SummarySuffix)},
		Timestamp:         timestamp,
		CompactionSummary: true,
		TokensBefore:      int64(tokensBefore),
	})
}

// IsSummaryMessage reports the structural marker, not content sniffing — a
// user can type the exact same text by hand, and treating that as the
// compaction point would lose the real history on replay.
func IsSummaryMessage(m message.Message) bool {
	return m.Kind == message.KindUser && m.User.CompactionSummary
}

// SummaryBody strips the wrapper markers. Not a summary → false.
func SummaryBody(m message.Message) (string, bool) {
	if m.Kind != message.KindUser || !m.User.CompactionSummary {
		return "", false
	}
	text := message.ContentsText(m.User.Content)
	if strings.HasPrefix(text, SummaryPrefix) && strings.HasSuffix(text, SummarySuffix) {
		return text[len(SummaryPrefix) : len(text)-len(SummarySuffix)], true
	}
	return text, true
}

// LastSummaryText finds the latest summary in the tail (the starting point of
// iterative compaction, not from scratch).
func LastSummaryText(messages []message.Message) (string, bool) {
	for i := len(messages) - 1; i >= 0; i-- {
		if text, ok := SummaryBody(messages[i]); ok {
			return text, true
		}
	}
	return "", false
}

// toolCallPath extracts `path` from a tool call's arguments (read / write /
// edit all use this key).
func toolCallPath(call message.ToolCall) string {
	var obj map[string]any
	if err := json.Unmarshal([]byte(call.Arguments), &obj); err != nil {
		return ""
	}
	path, _ := obj["path"].(string)
	return path
}

// FileLists extracts which files were read and which were modified.
//
// The two lists ride at the end of the summary — part of pi's summary format:
// after compaction the model still needs to know which files this session
// touched, otherwise it re-reads everything.
func FileLists(messages []message.Message) (read, modified []string) {
	contains := func(list []string, v string) bool {
		for _, item := range list {
			if item == v {
				return true
			}
		}
		return false
	}
	for _, m := range messages {
		for _, call := range m.ToolCalls() {
			path := toolCallPath(call)
			if path == "" {
				continue
			}
			switch call.Name {
			case "read":
				if !contains(read, path) {
					read = append(read, path)
				}
			case "write", "edit":
				if !contains(modified, path) {
					modified = append(modified, path)
				}
			}
		}
	}
	// The read list drops modified files (pi's computeFileOrders): a file
	// both read and modified counts as "modified", not "read-only".
	var readOnly []string
	for _, path := range read {
		if !contains(modified, path) {
			readOnly = append(readOnly, path)
		}
	}
	return readOnly, modified
}

// FormatFileOperations renders pi's <read-files> / <modified-files> sections.
func FormatFileOperations(read, modified []string) string {
	var sections []string
	if len(read) > 0 {
		sections = append(sections, "<read-files>\n"+strings.Join(read, "\n")+"\n</read-files>")
	}
	if len(modified) > 0 {
		sections = append(sections, "<modified-files>\n"+strings.Join(modified, "\n")+"\n</modified-files>")
	}
	if len(sections) == 0 {
		return ""
	}
	return "\n\n" + strings.Join(sections, "\n\n")
}
