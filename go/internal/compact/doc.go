// Package compact ports the pure core of core/compact: token estimation, the
// pi cut-point algorithm, threshold judgement, small-window clamps and the
// summary-message markers (semantics preserved in full per plan §2 X5). The
// summarization prompts and the RunCompact effect land with the compact
// phase; RunCompact's effect contract and reducer semantics live in phase 2.
package compact
