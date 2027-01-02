// 评审 F4：五条零覆盖路径的补测（MoonBit 侧同样无测，按 K2 在 Go 侧补齐）。
// 本文件覆盖 loop 侧四条；事件汇回灌 Enqueue 的那条在 runtime 包
// （TestEventSinkCanEnqueueDuringDelivery）。
package loop

import (
	"testing"

	"github.com/zt8989/pi-moon/go/internal/action"
	"github.com/zt8989/pi-moon/go/internal/common"
	"github.com/zt8989/pi-moon/go/internal/message"
	"github.com/zt8989/pi-moon/go/internal/state"
	"github.com/zt8989/pi-moon/go/internal/trace"
)

// dedupe_tool_call_ids：同一轮里模型返回重复 id —— 第二个调用改名为 #2，
// 改写放回 content，两个调用的结果都能配对（协议合法面）。
func TestDedupeToolCallIDsRenamesDuplicates(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	s, _ = Reduce(s, action.AgentRunAction{}, 103)
	dup := message.ToolCall{ID: "call_1", Name: "read", Arguments: "{}"}
	s, _ = Reduce(s, action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content: []message.Content{
				message.TextContent("两次都读"),
				message.ToolCallContent(dup),
				message.ToolCallContent(dup),
			},
			StopReason: "toolUse",
		},
	}}, 104)
	// 两个调用的 id 都在 pending 里，第二个带 #2 后缀。
	if len(s.PendingToolCalls) != 2 {
		t.Fatalf("pending = %d", len(s.PendingToolCalls))
	}
	if s.PendingToolCalls[0].ID != "call_1" || s.PendingToolCalls[1].ID != "call_1#2" {
		t.Fatalf("ids = %q %q", s.PendingToolCalls[0].ID, s.PendingToolCalls[1].ID)
	}
	// 改写放回了 content：assistant 消息里也是新 id。
	calls := s.Messages[1].ToolCalls()
	if len(calls) != 2 || calls[1].ID != "call_1#2" {
		t.Fatalf("message calls = %v", calls)
	}
	// 两条结果都能配对，无违规。
	s, _ = Reduce(s, action.ToolResultAction{Result: message.ToolResultPart{
		ToolCallID: "call_1", ToolName: "read",
		Content: []message.Content{message.TextContent("一")},
	}}, 105)
	s, _ = Reduce(s, action.ToolResultAction{Result: message.ToolResultPart{
		ToolCallID: "call_1#2", ToolName: "read",
		Content: []message.Content{message.TextContent("二")},
	}}, 106)
	if v := AsyncSafetyViolations(s); len(v) != 0 {
		t.Fatalf("violations = %v", v)
	}
	// 历史里已用过的 id 也参与判重：第一轮占了 call_1 与 call_1#2，新一轮
	// 再发 call_1 → 顺延到 call_1#3（MoonBit 的 used/claimed 循环同构）。
	s, _ = Reduce(s, action.ToolBatchDoneAction{Count: 2}, 107)
	s, _ = Reduce(s, action.AgentRunAction{}, 108)
	s, _ = Reduce(s, action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content:    []message.Content{message.ToolCallContent(dup)},
			StopReason: "toolUse",
		},
	}}, 109)
	if got := s.PendingToolCalls[len(s.PendingToolCalls)-1].ID; got != "call_1#3" {
		t.Fatalf("history-dup id = %q", got)
	}
}

// QueueDelivered 防重入：一条已在途（delivering_input 非空）时不接新的一条，
// 状态原样。
func TestQueueDeliveredReentryGuard(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("先跑起来"), 100)
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{
		Text: "排队的话", Kind: common.Steer,
	}}, 101)
	before := StateFingerprint(s)
	messagesBefore := len(s.Messages)
	// 在途占位：防重入守卫应拒绝。
	s.DeliveringInput = &state.QueuedInput{Text: "在途", At: 1}
	next, cmds := Reduce(s, action.QueueDeliveredAction{Input: action.QueuedInputAction{
		Text: "排队的话", Kind: common.Steer,
	}}, 102)
	// wiring 对 steer 投递照发 start_step（MoonBit 同构：防重入只挡迁移，
	// 不挡接线），但迁移被守卫拒绝 —— 状态原样、不进 messages。
	assertCmdNames(t, cmds, "action:step.start", "action:agent.run")
	if StateFingerprint(next) != before {
		t.Fatal("re-entry must leave the state untouched")
	}
	if len(next.Messages) != messagesBefore {
		t.Fatalf("messages = %d", len(next.Messages))
	}
}

// session.persisted 游标只进不退：旧游标不覆盖新游标。
func TestSessionPersistedOnlyMovesForward(t *testing.T) {
	s := loopTestState()
	s, _ = Reduce(s, action.SessionPersistedAction{UpToSeq: 5}, 100)
	if s.PersistedSeq != 5 {
		t.Fatalf("seq = %d", s.PersistedSeq)
	}
	s, _ = Reduce(s, action.SessionPersistedAction{UpToSeq: 3}, 101)
	if s.PersistedSeq != 5 {
		t.Fatalf("stale seq must not regress, got %d", s.PersistedSeq)
	}
	s, _ = Reduce(s, action.SessionPersistedAction{UpToSeq: 7}, 102)
	if s.PersistedSeq != 7 {
		t.Fatalf("seq = %d", s.PersistedSeq)
	}
}

// step.end 的 turn_steps 回退 quirk（原样保留）：容器关闭、total_steps+1，
// 但 turn_steps 回到迁移前的值 —— 与 MoonBit transition.mbt:679-682 逐句同构。
func TestStepEndQuirkPreserved(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("查"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	// 一步带一个工具结果，turn_steps/step_tool_calls 各自累积。
	s, _ = Reduce(s, action.LlmDoneAction{Data: action.LlmDoneData{
		Message: message.AssistantPart{
			Content: []message.Content{
				message.ToolCallContent(message.ToolCall{ID: "c1", Name: "read", Arguments: "{}"}),
			},
			StopReason: "toolUse",
		},
	}}, 103)
	s, _ = Reduce(s, action.ToolResultAction{Result: message.ToolResultPart{
		ToolCallID: "c1", ToolName: "read",
		Content: []message.Content{message.TextContent("内容")},
	}}, 104)
	if s.StepToolCalls != 1 {
		t.Fatalf("step tool calls = %d", s.StepToolCalls)
	}
	totalBefore := s.TotalSteps
	turnStepsBefore := s.TurnSteps
	s, _ = Reduce(s, action.StepEndAction{Data: action.StepEndData{
		StepIndex: 1, Status: "ok", ToolCalls: 1,
	}}, 105)
	// 容器关了、总数 +1。
	if s.HasOpenStepNode || s.TotalSteps != totalBefore+1 {
		t.Fatalf("container open=%v total=%d", s.HasOpenStepNode, s.TotalSteps)
	}
	// quirk：turn_steps 回到迁移前的值（close_step_node 的 +1 被本 handler
	// 覆盖回退）。
	if s.TurnSteps != turnStepsBefore {
		t.Fatalf("quirk: turn steps = %d, want %d", s.TurnSteps, turnStepsBefore)
	}
	// 树上有 step.end，标签带工具数。
	var endNode *trace.Node
	for _, id := range s.Trace.Order {
		if node := s.Trace.Nodes[id]; node.Kind == trace.KindStepEnd {
			n := node
			endNode = &n
		}
	}
	if endNode == nil || !contains(endNode.Label, "1 个工具调用") {
		t.Fatalf("step.end label = %+v", endNode)
	}
}

// dropFirst 回归（跨侧指纹对照抓出的真 bug）：多条排队时投递一条只丢头部，
// 其余原位保留 —— 修前 make(len:0)+copy 把整条队列清空，排队输入静默蒸发。
func TestDropFirstKeepsTail(t *testing.T) {
	s := loopTestLoaded()
	s, _ = Reduce(s, user("第一问"), 100)
	s, _ = Reduce(s, action.TurnStartAction{}, 101)
	s, _ = Reduce(s, action.StepStartAction{}, 102)
	// 两条排队（QueueInput 在跑分支）。
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{
		Text: "第一条", Kind: common.Steer,
	}}, 103)
	s, _ = Reduce(s, action.QueueInputAction{Input: action.QueuedInputAction{
		Text: "第二条", Kind: common.Steer,
	}}, 104)
	if len(s.SteerQueue) != 2 {
		t.Fatalf("queue = %d", len(s.SteerQueue))
	}
	// 模型说完 → turn.end 投递第一条，第二条留在队列。
	s, _ = Reduce(s, llmDone([]message.Content{message.TextContent("第一答")}, "stop", nil), 105)
	s, _ = Reduce(s, action.TurnEndAction{}, 106)
	if len(s.SteerQueue) != 1 || s.SteerQueue[0].Text != "第二条" {
		t.Fatalf("queue after deliver = %+v", s.SteerQueue)
	}
	// 第二回合说完 → turn.end 投递第二条，队列清空；消息序列：
	// u(第一问) / a(第一答) / u(第一条) / a(第二答) / u(第二条)。
	s, _ = Reduce(s, llmDone([]message.Content{message.TextContent("第二答")}, "stop", nil), 107)
	s, _ = Reduce(s, action.TurnEndAction{}, 108)
	if len(s.SteerQueue) != 0 {
		t.Fatalf("queue = %d", len(s.SteerQueue))
	}
	texts := make([]string, 0, len(s.Messages))
	for _, m := range s.Messages {
		texts = append(texts, m.Text())
	}
	expect := []string{"第一问", "第一答", "第一条", "第二答", "第二条"}
	if len(texts) != len(expect) {
		t.Fatalf("messages = %v", texts)
	}
	for i, e := range expect {
		if texts[i] != e {
			t.Fatalf("msg[%d] = %q, want %q", i, texts[i], e)
		}
	}
}
