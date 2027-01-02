// compactops.go ports core/loop/compact_ops.mbt: whether to compact, and why.
//
// It lives in loop rather than compact: the criteria read state (messages /
// window / the last error), while internal/compact deliberately depends only
// on message — that is what keeps the cut-point algorithm testable apart
// from the loop.
//
// Three paths (same semantics as pi's _checkCompaction):
//   - manual: the user ran /compact — no thresholds, no enabled check
//     (enabled=false turns off AUTOMATIC compaction only);
//   - overflow: the provider reported a context overflow (including "silent
//     overflow" — some gateways accept the oversized request, return
//     normally, and only give it away in usage);
//   - threshold: usage past window − reserve.
package loop

import (
	"strings"

	"github.com/zt8989/pi-moon/go/internal/compact"
	"github.com/zt8989/pi-moon/go/internal/state"
)

// CompactDecision: whether to compact, why, and the context size at decision
// time (0/false when unknown).
type CompactDecision struct {
	Should        bool
	Reason        *compact.CompactReason
	ContextTokens int
	HasContext    bool
}

// LooksLikeContextOverflow: does the provider's error text look like a
// context overflow?
//
// pi's isContextOverflow maintains 40+ providers' wordings; only the most
// common few live here. A wrong guess costs "should have compacted, didn't"
// (the next round fails again) or "compacted for nothing" — neither breaks
// correctness.
func LooksLikeContextOverflow(errMsg string) bool {
	text := strings.ToLower(errMsg)
	needles := []string{
		"context length", "context window", "maximum context", "too many tokens",
		"prompt is too long", "reduce the length", "exceeds the model",
		"上下文长度", "上下文窗口", "超出上下文",
	}
	for _, n := range needles {
		if strings.Contains(text, n) {
			return true
		}
	}
	return false
}

// DecideCompaction: whether to compact, and why.
//
// manual wins immediately: the user asked; thresholds and enabled must not
// stand in the way — enabled=false turns off the AUTOMATIC compaction.
func DecideCompaction(s state.AgentState, manual bool) CompactDecision {
	contextTokens, hasContext := compact.LastContextTokens(s.Messages)
	window := s.Model.ContextWindow
	settings := compact.EffectiveSettings(s.CompactSettings, window)
	if manual {
		r := compact.ReasonManual
		return CompactDecision{Should: true, Reason: &r, ContextTokens: contextTokens, HasContext: hasContext}
	}
	if !settings.Enabled {
		return CompactDecision{ContextTokens: contextTokens, HasContext: hasContext}
	}
	// Overflow: the provider said so, or "silent overflow" (accepted, but
	// usage gives it away).
	if s.HasError && LooksLikeContextOverflow(s.Error) {
		r := compact.ReasonOverflow
		return CompactDecision{Should: true, Reason: &r, ContextTokens: contextTokens, HasContext: hasContext}
	}
	if window > 0 && hasContext {
		if compact.ShouldCompact(contextTokens, window, settings) {
			r := compact.ReasonThreshold
			return CompactDecision{Should: true, Reason: &r, ContextTokens: contextTokens, HasContext: hasContext}
		}
	}
	return CompactDecision{ContextTokens: contextTokens, HasContext: hasContext}
}
