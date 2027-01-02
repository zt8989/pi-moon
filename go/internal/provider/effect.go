package provider

import "time"

// effect.go: the provider's consumption surface for the kernel — hooks,
// per-call options and the entry that phases 2+ wire into the effect table.
// MoonBit spec: core/provider/effect.mbt.

// ProviderHooks are the render / control callbacks the effect invokes while
// the stream is running. Dispatch does not exist until phase 2, so OnTick is
// a bare checkpoint (the kernel passes a dispatch-sending closure there).
type ProviderHooks struct {
	// OnContent / OnThinking receive visible deltas while the stream runs
	// (write-to-terminal is the kernel's default hook).
	OnContent  func(text string)
	OnThinking func(text string)
	// ShouldAbort is polled at chunk boundaries and while waiting; a hit
	// keeps whatever partial output exists (stop_reason aborted, tool-call
	// blocks stripped) or fails with the aborted kind when nothing arrived.
	ShouldAbort func() bool
	// Unattended is asked once per request, when assembling it: true appends
	// the tail note (system-end block on Anthropic, trailing system message
	// on OpenAI); the request bytes are otherwise identical.
	Unattended func() bool
	// OnTick is a safe point between chunks / before each wait (steer queue
	// delivery lands here in phase 2).
	OnTick func()
}

// NoopHooks mirrors noop_hooks: everything inert.
func NoopHooks() ProviderHooks {
	return ProviderHooks{
		OnContent:   func(string) {},
		OnThinking:  func(string) {},
		ShouldAbort: func() bool { return false },
		Unattended:  func() bool { return false },
		OnTick:      func() {},
	}
}

// fillHooks backfills nil callbacks so the run loop never nil-checks.
func fillHooks(h ProviderHooks) ProviderHooks {
	if h.OnContent == nil {
		h.OnContent = func(string) {}
	}
	if h.OnThinking == nil {
		h.OnThinking = func(string) {}
	}
	if h.ShouldAbort == nil {
		h.ShouldAbort = func() bool { return false }
	}
	if h.Unattended == nil {
		h.Unattended = func() bool { return false }
	}
	if h.OnTick == nil {
		h.OnTick = func() {}
	}
	return h
}

// UnattendedNote is the per-turn autonomous-wrapup sentence appended when no
// one is watching. Work-style only, never task facts; it must not touch the
// system head (prefix caching requires the head byte-stable) — it appears at
// the tail only.
const UnattendedNote = "You are running unattended: no one will answer questions or confirm choices, so work until the task is complete, " +
	"verify the result yourself (run the relevant checks), and end with a concise summary of what changed and what you verified."

// ChatOptions carries one call's knobs (core/provider ChatOptions). CLI units
// are seconds; this layer is milliseconds.
type ChatOptions struct {
	// APIKey overrides the configured credential (--api-key).
	APIKey string
	// ThinkingLevel overrides the configured level (--thinking).
	ThinkingLevel string
	Temperature   *float64
	// MaxTokens is the answer budget (--max-tokens); 0 = unset.
	MaxTokens int
	// IdleTimeoutMs: this long without a model event kills the call. Heartbeat
	// comments / blank lines / payload-less chunks do not extend it (#62).
	IdleTimeoutMs int64
	// MaxCallTimeMs caps one attempt's total wall time; 0 = unlimited. Real
	// deltas keep arriving and the stream still never ends — this is the last
	// resort (#59). Counted per attempt: retries start it over.
	MaxCallTimeMs int64
	// Attempt / MaxAttempts feed the error message context only (the kernel
	// owns retry counting; the effect reads, never writes).
	Attempt     int
	MaxAttempts int
}

// ChatOptionsDefaults mirrors ChatOptions::defaults: 120s idle budget, no
// total cap, attempt 1 of 2 (the kernel state's default).
func ChatOptionsDefaults() ChatOptions {
	return ChatOptions{
		IdleTimeoutMs: 120000,
		MaxCallTimeMs: 0,
		Attempt:       1,
		MaxAttempts:   2,
	}
}

func (o ChatOptions) attemptNumber() int {
	if o.Attempt < 1 {
		return 1
	}
	return o.Attempt
}

func (o ChatOptions) attemptMax() int {
	if o.MaxAttempts < 1 {
		return 2
	}
	return o.MaxAttempts
}

// Outcome is one call's terminal result: exactly one of Message / Failure is
// set. Notices carry one-time stderr-bound texts (thinking downgrade).
type Outcome struct {
	Message *AssistantMessage
	Failure *LlmFailure
	Notices []string
}

// StartedAt is when the call began (error-context formatting uses the wall
// clock; the loop's reducers stay clock-free in phase 2 — this layer is the
// effect, it may read the clock).
var _ = time.Now
