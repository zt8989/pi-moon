// Package loop ports core/loop: the transition table (action → next state),
// the wiring table (action → Cmds), the Cmd data model, the trace helpers,
// the compaction decision and the async-safety invariants with the state
// fingerprint (the bounded enumerator's dedup key). reduce() joins
// transition + wiring, wiring reading the post-transition state.
package loop
