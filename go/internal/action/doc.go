// Package action ports core/action: everything is an Action — the agent is
// just the AgentRun action, level with ToolCall and LlmDone; who executes it
// is the injected effect table's business, not the reducer's.
package action
