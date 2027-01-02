// safety.go ports core/loop/safety.mbt: machine-checkable async-safety
// invariants — the single source of truth for the properties.
//
// vHarness (arXiv 2612.20556) proves these in Verus; this project has no
// proof toolchain, so the compromise is: the properties are one pure
// function, asyncSafetyViolations(state), shared by three consumers:
//  1. scenario regression (safety_test.go) — hand-picked race paths;
//  2. bounded enumeration (modelcheck_test.go) — every action sequence up
//     to depth N, fingerprint-deduped, every reachable state checked;
//  3. composition testing (runtime composition_test.go) — the whole loop on
//     an injected host effect table, kernel decisions vs host behavior.
//
// Property list (numbers match docs/async-safety.md):
//
//	P1 result pairing: one toolCall, exactly one same-id result; duplicates
//	   ignored;
//	P4 protocol legality: results follow their calls; no unowned result;
//	P-Idle: after a turn ends, no tails (open containers, unpaired calls,
//	   running tools);
//	P-Exec: every tool in executing is in pending_tool_calls (two books
//	   agree).
package loop

import (
	"fmt"
	"strconv"
	"strings"

	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
)

// AsyncSafetyViolations collects the currently violated properties. Empty
// slice = all hold. Read-only pure function: no state mutation, no errors.
// Callers (tests / the enumerator) decide what to do with violations.
func AsyncSafetyViolations(s state.AgentState) []string {
	var bad []string
	// Calls vs results in messages: P1 / P4.
	var open []string
	var seenResults []string
	for _, m := range s.Messages {
		switch m.Kind {
		case message.KindAssistant:
			for _, block := range m.Assistant.Content {
				if block.Kind == message.ContentToolCall {
					open = append(open, block.Call.ID)
				}
			}
		case message.KindToolResult:
			// P4: the result must pair with an unclosed call.
			found := false
			for i, id := range open {
				if id == m.Result.ToolCallID {
					found = true
					open = append(open[:i], open[i+1:]...)
					break
				}
			}
			if !found {
				bad = append(bad, "P4: toolResult 没有匹配的在先调用 id="+m.Result.ToolCallID)
			}
			// P1: at most one result per id.
			if containsString(seenResults, m.Result.ToolCallID) {
				bad = append(bad, "P1: toolResult 重复 id="+m.Result.ToolCallID)
			} else {
				seenResults = append(seenResults, m.Result.ToolCallID)
			}
		}
	}
	// P4 (closing face): at idle, messages may not carry unpaired calls —
	// otherwise the next request is an illegal "call without result" sequence.
	if len(open) > 0 && s.Phase == common.PhaseIdle {
		bad = append(bad, fmt.Sprintf("P-Idle: idle 但消息里还有 %d 个未配对的调用", len(open)))
	}
	// P-Idle: no tails after the turn ends.
	if s.Phase == common.PhaseIdle {
		if len(s.PendingToolCalls) > 0 {
			bad = append(bad, fmt.Sprintf("P-Idle: idle 但还有 %d 个待配对调用", len(s.PendingToolCalls)))
		}
		if len(s.Executing) > 0 {
			bad = append(bad, fmt.Sprintf("P-Idle: idle 但还有 %d 个执行中的工具", len(s.Executing)))
		}
		// The turn container INTENTIONALLY stays open until the next hop:
		// idle lands first, turn.end is wired immediately after (followUp /
		// steer delivery lives inside TurnEnd). The composition observer
		// sees this transient; it is not a violation. Step / tool nodes /
		// the two books close atomically with idle.
		if s.HasOpenStepNode {
			bad = append(bad, "P-Idle: idle 但 step 容器还开着")
		}
		if len(s.OpenToolNodeIDs) > 0 {
			bad = append(bad, "P-Idle: idle 但还有开着的工具节点")
		}
	}
	// P-Exec: the two books agree.
	for _, tool := range s.Executing {
		found := false
		for _, call := range s.PendingToolCalls {
			if call.ID == tool.Call.ID {
				found = true
				break
			}
		}
		if !found {
			bad = append(bad, "P-Exec: executing 里的工具不在 pending_tool_calls id="+tool.Call.ID)
		}
	}
	return bad
}

// StateFingerprint is the enumerator's dedup key: a coarse digest of the
// fields that shape the state space. States with the same fingerprint are
// property-equivalent (conservative: distinct fingerprints may still be
// equivalent states — that only costs dedup efficiency, not correctness).
func StateFingerprint(s state.AgentState) string {
	var b strings.Builder
	b.WriteString(s.Phase.Name())
	b.WriteString("|a=")
	b.WriteString(strconv.FormatBool(s.Aborted))
	b.WriteString("|c=")
	b.WriteString(strconv.FormatBool(s.Compacting))
	b.WriteString(strconv.FormatBool(s.CompactRequested))
	b.WriteString("|m=")
	b.WriteString(strconv.Itoa(len(s.Messages)))
	for _, m := range s.Messages {
		switch m.Kind {
		case message.KindUser:
			b.WriteString("u")
		case message.KindAssistant:
			b.WriteString("a")
			for _, block := range m.Assistant.Content {
				if block.Kind == message.ContentToolCall {
					b.WriteString("T")
				} else {
					b.WriteString(".")
				}
			}
		case message.KindToolResult:
			b.WriteString("r")
			b.WriteString(strconv.FormatBool(m.Result.IsError))
		case message.KindSystem:
			b.WriteString("s")
		}
	}
	b.WriteString("|p=")
	b.WriteString(strconv.Itoa(len(s.PendingToolCalls)))
	b.WriteString("|e=")
	b.WriteString(strconv.Itoa(len(s.Executing)))
	b.WriteString("|q=")
	b.WriteString(strconv.Itoa(len(s.SteerQueue)))
	b.WriteString("/")
	b.WriteString(strconv.Itoa(len(s.FollowUpQueue)))
	b.WriteString("|ot=")
	if s.HasOpenTurnNode {
		b.WriteString("1")
	} else {
		b.WriteString("0")
	}
	b.WriteString("|os=")
	if s.HasOpenStepNode {
		b.WriteString("1")
	} else {
		b.WriteString("0")
	}
	b.WriteString("|sr=")
	if s.StopReason != nil {
		b.WriteString(s.StopReason.Name())
	} else {
		b.WriteString("-")
	}
	return b.String()
}
