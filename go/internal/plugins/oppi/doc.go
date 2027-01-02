// Package oppi is the built-in oppi plugin (plan §0.4 D11, r8): registers
// through the phase-2 ToolRoute / AssembleRequest seam to overlay the four
// default tools (bash / read / edit / write) with MoonBit P1–P4 semantics plus
// W4 (\r folding), W5 (argument aliases + full-table missing-arg errors), and
// W6 (edits[] + diff echo + image path + write summary). Unregistered, the
// core stays byte-identical to the pi default.
package oppi
