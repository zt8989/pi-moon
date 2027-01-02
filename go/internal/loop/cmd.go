// cmd.go ports core/loop/cmd.mbt: Cmd is the ONLY kind of side-effect
// description the reducer can return.
//
// It is data, not a closure — so "which effects should this action trigger"
// can be asserted directly in tests without touching the network. This is
// where the project differs from redux-loop's opaque DOM Cmds: these are
// inspectable data. The runtime interprets them:
//   - Redispatch → hand the action back to the reducer (one loop step);
//   - RunAgent / RunTools / RunCompact → hand to the injected effect table.
package loop

import (
	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/message"
)

// CmdKind discriminates commands.
type CmdKind int

const (
	// CmdNoop does nothing; handy as a placeholder in batches.
	CmdNoop CmdKind = iota
	// CmdBatch groups commands; the runtime flattens it in order (nesting
	// never gets lost).
	CmdBatch
	// CmdRedispatch hands the action back to the reducer.
	CmdRedispatch
	// CmdRunAgent runs one dialogue round (= one LLM call).
	CmdRunAgent
	// CmdRunTools executes a batch of tool calls.
	CmdRunTools
	// CmdRunCompact compacts the context: reads state.compact_plan → one
	// summary request → a compact.done comes back.
	CmdRunCompact
)

// Cmd is one effect description (leaf of the command tree).
type Cmd struct {
	Kind CmdKind
	// Action is set for CmdRedispatch.
	Action action.AgentAction
	// Text is AgentRun's optional note payload.
	Text    string
	HasText bool
	// Calls is set for CmdRunTools.
	Calls []message.ToolCall
	// Leaves is set for CmdBatch.
	Leaves []Cmd
}

// Batch groups commands (order preserved).
func Batch(cmds ...Cmd) Cmd { return Cmd{Kind: CmdBatch, Leaves: cmds} }

// Redispatch builds a redispatch command.
func Redispatch(a action.AgentAction) Cmd {
	return Cmd{Kind: CmdRedispatch, Action: a}
}

// RunAgentCmd builds the run-agent command.
func RunAgentCmd(text string, hasText bool) Cmd {
	return Cmd{Kind: CmdRunAgent, Text: text, HasText: hasText}
}

// RunToolsCmd builds the run-tools command.
func RunToolsCmd(calls []message.ToolCall) Cmd {
	return Cmd{Kind: CmdRunTools, Calls: calls}
}

// RunCompactCmd builds the run-compact command.
func RunCompactCmd() Cmd { return Cmd{Kind: CmdRunCompact} }

// FlattenCmds flattens nested batches into leaf commands, dropping noops.
//
// A past project bit us here: wiring returned a bare Cmd which got wrapped
// again in a list, and redux-loop swallowed the inner [] of NESTED lists —
// that action neither executed nor errored. Flattening once at the entry
// makes nesting invisible to the runtime by construction.
func FlattenCmds(cmds []Cmd) []Cmd {
	out := make([]Cmd, 0, len(cmds))
	for _, cmd := range cmds {
		flattenInto(cmd, &out)
	}
	return out
}

func flattenInto(cmd Cmd, out *[]Cmd) {
	switch cmd.Kind {
	case CmdNoop:
		return
	case CmdBatch:
		for _, leaf := range cmd.Leaves {
			flattenInto(leaf, out)
		}
	default:
		*out = append(*out, cmd)
	}
}

// StartStepCmd opens the next step: step.start first (open the container),
// then agent.run (the actual LLM call).
func StartStepCmd() Cmd {
	return Batch(Redispatch(action.StepStartAction{}), Redispatch(action.AgentRunAction{}))
}

// CloseTurnCmd closes shop: one turn.end. The detour is required: llm.done /
// llm.failed come back to the reducer from an effect — mutating state there
// directly would skip "the turn container is closed by turn.end", the tree
// would lack a closure point, and followUp could never open a new turn.
func CloseTurnCmd() Cmd { return Redispatch(action.TurnEndAction{}) }
