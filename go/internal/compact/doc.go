// Package compact ports the pure core of core/compact: token estimation, the
// pi cut-point algorithm, threshold judgement, small-window clamps and the
// summary-message markers (semantics preserved in full per plan §2 X5).
// RunCompact's effect contract and reducer semantics live in phase 2; the
// summarization prompts and the real RunCompact effect (summary.mbt +
// summarization_call) land with the context/prompt translation that consumes
// them and the phase-7 CLI wiring — the plan has no separate compact phase
// (review F10 wording fix).
package compact
