// Package runtime will port core/runtime as a single-goroutine driver:
// EffectTable, Dispatch, EventSink and the anti-livelock budget (plan §3.1,
// phase 2; the interface it consumes is frozen by phase 1's provider layer).
package runtime
