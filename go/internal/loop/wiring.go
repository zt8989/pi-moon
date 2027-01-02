// wiring.go ports core/loop/wiring.mbt: the action → which-Cmds table (pure
// data, nothing beyond plain ifs).
//
// It lives apart from the transition table because the two answer different
// questions: transition answers "what does the state become", wiring answers
// "who moves next". With them apart, llm.failed's retry is written in one
// place: the transition computes retrying, wiring only reads that fact.
//
// WIRING READS THE POST-TRANSITION STATE (the reduce() contract) — see
// transition.go.
package loop

import (
	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/state"
)

// deliverQueued takes one queued input and assembles QueueDelivered. Only
// call it after the reducer said it's time — it does no timing checks itself.
func deliverQueued(s state.AgentState, kind common.QueueKind) (Cmd, bool) {
	queue := s.SteerQueue
	if kind == common.FollowUp {
		queue = s.FollowUpQueue
	}
	head, ok := queueHead(queue)
	if !ok {
		return Cmd{}, false
	}
	return Redispatch(action.QueueDeliveredAction{Input: action.QueuedInputAction{
		Text:    head.Text,
		Content: head.Content,
		Kind:    kind,
	}}), true
}

// Wiring maps an action (with the post-transition state) to commands.
func Wiring(a action.AgentAction, s state.AgentState) []Cmd {
	switch act := a.(type) {
	// A new user line → open the turn container → open the first step.
	//
	// Order matters: TurnStart's transition fills open_turn_node_id first,
	// so StepStart can hang under it (not under the user node).
	//
	// Here ONLY turn.start is sent: turn.start's wiring fires start_step().
	// Sending both would call the LLM twice, the second result overwriting
	// the first — the tree would show two llm.result siblings, symptom:
	// "the model answered twice".
	case action.UserMessageAction:
		return []Cmd{Redispatch(action.TurnStartAction{})}

	case action.TurnStartAction:
		return []Cmd{StartStepCmd()}

	case action.TurnEndAction:
		// After closing the turn there may be more: followUp is defined as
		// "keep chatting when the model is done". The new turn container and
		// its followUp message were already opened/inserted BY THE
		// TRANSITION, so only "make it run" remains.
		//
		// The check must look at open_turn_node_id, not the queues — the
		// transition already took that followUp out of the queue; looking at
		// the queue again is None exactly when there was one.
		if s.HasOpenTurnNode {
			return []Cmd{StartStepCmd()}
		}
		return nil

	case action.TurnContinueAction:
		// The check must see all three, mirroring the transition's guards.
		// Phase alone would read a second /continue while running as
		// accepted.
		if s.Phase == common.PhaseThinking && !s.HasOpenTurnNode {
			return []Cmd{Redispatch(action.TurnStartAction{})}
		}
		return nil

	// step.start only opens the container; the LLM-calling Cmd ships
	// together with it from start_step_cmd().
	case action.StepStartAction:
		return nil
	// step.end only changes state (closes the container, total_steps+1).
	case action.StepEndAction:
		return nil

	case action.AgentRunAction:
		return []Cmd{RunAgentCmd(act.Text, act.HasText)}

	// Queued lines arriving.
	//
	// The transition already handled the idle case (converted straight into
	// user.message) — there the phase went thinking with the turn container
	// not yet open, so a turn.start is added here (it brings start_step
	// along).
	//
	// The check is "is the turn container open", not the phase: idle-
	// converted-to-user.message and real queuing both leave the phase
	// thinking; only the container distinguishes them.
	case action.QueueInputAction:
		if !s.HasOpenTurnNode && s.Phase != common.PhaseIdle {
			return []Cmd{Redispatch(action.TurnStartAction{})}
		}
		return nil

	case action.QueueDeliveredAction:
		// What happens after delivery depends on the column:
		//   - steer: start the next step right after delivery (the model has
		//     not seen the new line yet; run it now);
		//   - followUp: open the new turn right after (old turn closed + new
		//     container + that message — all done in the transition). Without
		//     it, the line would be "one more line appeared after the model
		//     finished, and nobody answers it".
		if act.Input.Kind == common.Steer {
			return []Cmd{StartStepCmd()}
		}
		if s.DeliveringInput != nil {
			// Blocked by the re-entry guard: nothing happened.
			return nil
		}
		if !s.HasOpenTurnNode {
			return nil
		}
		return []Cmd{StartStepCmd()}

	// Before the stream starts, send one action: the UI lights "generating"
	// on it instead of waiting for the first delta.
	case action.LlmStartedAction:
		return nil

	case action.LlmDoneAction:
		// Note: wiring gets the POST-transition state, and llm.done's
		// transition already pushed the phase to calling-tools — so
		// `phase == thinking` would be forever false and tools would never
		// run. The real check is "this reply actually carried tool calls".
		calls := act.Data.Message.ToolCalls()
		if len(calls) == 0 {
			return []Cmd{CloseTurnCmd()}
		}
		// RunTools directly (not a redispatch): tool attempt nodes are opened
		// by ToolStart's transition, and ToolStart is the first action
		// RunTools dispatches anyway.
		return []Cmd{RunToolsCmd(calls)}

	case action.LlmFailedAction:
		// The reducer already decided: retrying == retryable with budget
		// left, and the phase stayed thinking. The retry's step container is
		// ALREADY open, so only one agent.run goes out to spin the loop.
		if s.Retrying {
			return []Cmd{Redispatch(action.AgentRunAction{})}
		}
		return []Cmd{CloseTurnCmd()}

	case action.LlmGiveupAction:
		return []Cmd{CloseTurnCmd()}

	case action.ToolCallAction:
		return []Cmd{RunToolsCmd(act.Calls)}

	case action.ToolBatchDoneAction:
		// Turn cap hit: the transition already pushed the phase to idle and
		// left a stop node. Close shop.
		if s.Phase == common.PhaseIdle {
			return []Cmd{CloseTurnCmd()}
		}
		// 1. steer queue non-empty → deliver it and immediately start the
		//    next step (aligned with pi: after the current step's tools,
		//    before the next LLM call). Order matters: steer wins over
		//    "start next step", otherwise the model would run one LLM round
		//    without having seen the new line.
		if cmd, ok := deliverQueued(s, common.Steer); ok {
			return []Cmd{cmd}
		}
		return []Cmd{StartStepCmd()}

	// ── compaction ──
	//
	// No cut point found (history too short / all inside the keep window)
	// sends no effect: it answers with a compact.done, summarized_count = 0.
	// Silence is the worst feedback — the user thinks it compacted while the
	// history never changed.
	case action.CompactRequestAction:
		if !s.CompactRequested {
			return nil
		}
		if s.CompactPlan != nil {
			return []Cmd{RunCompactCmd()}
		}
		return []Cmd{Redispatch(action.CompactDoneAction{Data: action.CompactDoneData{
			Messages:        s.Messages,
			Summary:         "",
			TokensBefore:    0,
			SummarizedCount: 0,
			KeptCount:       len(s.Messages),
			Usage:           nil,
		}})}

	// UI events take no Cmds: display-state changes never cause effects.
	// They reduce synchronously via DispatchUI, not through the external
	// queue.
	case action.UiAction:
		return nil
	}
	return nil
}

// Reduce is one full reducer step: transition → wiring.
//
// It returns a command ARRAY, not a single Cmd: the runtime flattens
// uniformly (see FlattenCmds), so "wrapped once more into a nested list that
// then gets swallowed" cannot happen here by construction.
func Reduce(s state.AgentState, a action.AgentAction, now int64) (state.AgentState, []Cmd) {
	next := Transition(s, a, now)
	cmds := Wiring(a, next)
	return next, cmds
}
