// async safety 场景语料：竞态与中断路径的性质回归。
//
// 借 vHarness（arXiv 2612.20556）的口径给本项目的内核立下显式性质，每条
// 场景测试都是「往环里按某个时机注入一条 action，然后断言性质仍然成立」：
//
//   P1（结果配对）   每个 toolCall 恰好对应一条同 id 的 toolResult；
//                    重复结果被忽略，不产生第二条。
//   P2（取消完整性） abort.request 之后：不再起新的 LLM 调用；
//                    队列里的 followUp / steer 不被自动投递；
//                    回合以 TurnAborted 收尾，树上留有停止节点。
//   P3（中断安全）   action 只在边界进入（run-to-completion dispatch），
//                    任何注入点之后消息序列仍然协议合法。
//   P4（协议合法性） messages 里每条 toolCall 块都有匹配的 toolResult，
//                    且顺序合法 —— 下一轮请求不会因半截工具而非法。
//
// 这些是纯函数层的断言：不接 effect，竞态用「手工按序注入 action」建模。
// effect 侧的钩子（should_abort / 杀进程）由 @tools 与 @provider 的测试盯。

///|
fn safety_state() -> @state.AgentState {
  @state.create_initial_state({
    system_prompt: "你是助手",
    provider_name: "demo",
    model_id: "demo-1",
    thinking_level: "off",
    tool_names: ["read"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-safety",
    cwd: "/tmp",
    session_path: "",
    trace: None,
  })
}

///|
fn safety_loaded() -> @state.AgentState {
  let (state, _) = reduce(
    safety_state(),
    @action.PromptInit({ system_prompt: "你是助手", tools: [], }),
    10L,
  )
  let (state, _) = reduce(
    state,
    @action.ModelInit({
      provider: "demo",
      model_id: "demo-1",
      thinking_level: "off",
      reasoning: false,
      capabilities: @action.no_capabilities,
      context_window: 1000,
    }),
    11L,
  )
  state
}

///|
fn safety_call(id : String) -> @message.ToolCall {
  { id, name: "read", arguments: "{\"path\":\"a.md\"}", }
}

///|
fn safety_result(id : String, is_error : Bool) -> @message.ToolResultPart {
  {
    tool_call_id: id,
    tool_name: "read",
    content: [@message.Text(if is_error { "用户中断" } else { "内容" })],
    is_error,
    timestamp: 0L,
  }
}

///|
fn queued(text : String) -> @action.QueuedInputAction {
  { text, content: [], kind: @common.Steer, }
}

///|
/// P4 / P1：messages 协议合法性 —— 每个 toolCall 块都有匹配且**在前**的
/// toolResult；没有任何调用缺结果。这是发给模型的序列，坏了就是非法请求。
fn assert_protocol_legal(state : @state.AgentState) -> Unit raise {
  let open : Array[String] = []
  for message in state.messages {
    match message {
      @message.AssistantMsg(assistant) =>
        for block in assistant.content {
          match block {
            @message.ToolCallBlock(call) => open.push(call.id)
            _ => ()
          }
        }
      @message.ToolResultMsg(result) => {
        // 结果必须对应一个还没收尾的调用（先 call 后 result，恰好一次）。
        let mut found = false
        let mut index = 0
        while index < open.length() {
          if open[index] == result.tool_call_id {
            found = true
            let _ = open.remove(index)
            break
          } else {
            index = index + 1
          }
        }
        assert_true(found)
      }
      _ => ()
    }
  }
  assert_eq(open, [])
}

///|
/// P2 的机器可查形态：回合已收工且结局是「用户中断」。
fn assert_turn_aborted(state : @state.AgentState) -> Unit raise {
  assert_eq(state.phase, @common.Idle)
  assert_eq(state.stop_reason, Some(@common.StopReason::Aborted))
  assert_eq(state.stop_cause, Some(@common.CauseUser))
  // 回合容器要等 turn.end 才关（各场景在 TurnEnd 后自行断言）。
}

///|
fn trace_kinds(state : @state.AgentState) -> Array[@trace.TraceNodeKind] {
  let kinds : Array[@trace.TraceNodeKind] = []
  for id in state.trace.order {
    match state.trace.nodes.get(id) {
      Some(node) => kinds.push(node.kind)
      None => ()
    }
  }
  kinds
}

///|
fn llm_done_with_tools(state : @state.AgentState, id : String) -> @action.AgentAction {
  @action.LlmDone({
    message: {
      content: [
        @message.Text("我看一下"),
        @message.ToolCallBlock(safety_call(id)),
      ],
      stop_reason: "toolUse",
      error_message: None,
      usage: None,
      timestamp: 0L,
    },
    node_id: None,
  })
}

///|
fn step_of(state : @state.AgentState) -> Int32 {
  state.total_steps
}

///|
// ── 场景 1：abort 到达时工具批次还在跑，批次正常跑完 ──
//
// 症状史（修复前）：tool.batch.done 之后接线照常 start_step → agent.run，
// 多烧一次 LLM 请求（它会被 should_abort 立刻掐断），树上多一个 aborted 节点；
// 若 effect 表没有钩子（demo / 远程表），回合甚至继续跑完。
test "abort 贯穿工具批次：batch.done 收回合，不再起 LLM 调用" {
  let state = safety_loaded()
  let (state, _) = reduce(state, user("查一下"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(state, llm_done_with_tools(state, "call_1"), 104L)
  assert_eq(state.phase, @common.CallingTools)
  let (state, _) = reduce(state, @action.ToolStart(safety_call("call_1")), 105L)
  // 用户按 Esc：内核看到 abort.request。
  let (state, cmds) = reduce(state, @action.AbortRequest, 106L)
  assert_true(state.aborted)
  // abort.request 本身不发命令：真的掐断在 effect 侧。
  assert_eq(cmds, [])
  // 工具批次照常跑完（effect 侧没有钩子，或中断点落在最后一条之后）。
  let (state, _) = reduce(state, @action.ToolResult(safety_result("call_1", false)), 107L)
  let (state, cmds) = reduce(state, @action.ToolBatchDone(1), 108L)
  assert_turn_aborted(state)
  // 收工：只有 turn.end，绝无新的 run-agent。
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  assert_protocol_legal(state)
  let (state, _) = reduce(state, @action.TurnEnd, 109L)
  assert_eq(state.phase, @common.Idle)
  assert_true(step_of(state) == 1)
  // 树上有停止节点，理由可查。
  let kinds = trace_kinds(state)
  assert_true(kinds.contains(@trace.StopNode))
}

///|
// ── 场景 2：中断后队列不被自动投递 ──
//
// 症状史（修复前）：用户按 Esc 中断，turn.end 的迁移照常把 followUp /
// steer 投出去、自动开新回合 —— 用户明确说了「停」，系统却接着往下跑。
test "中断后 turn.end 不投递队列：取消不能放出排在后面的动作" {
  let state = safety_loaded()
  let (state, _) = reduce(state, user("第一句"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  // 生成中用户插了一句（steer 队列），然后按了 Esc。
  let (state, _) = reduce(state, @action.QueueInput(queued("生成中插的话")), 104L)
  let (state, _) = reduce(state, @action.AbortRequest, 105L)
  // 模型半截话作为 aborted 消息交回来（pi 同口径：用户看到自己停在哪）。
  let (state, _) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("半截…")],
        stop_reason: "aborted",
        error_message: None,
        usage: None,
        timestamp: 0L,
      },
      node_id: None,
    }),
    106L,
  )
  let (state, _) = reduce(state, @action.TurnEnd, 107L)
  assert_turn_aborted(state)
  // 队列原封不动：话留在队列里，等用户自己决定（Esc 取回 / /continue）。
  assert_eq(state.steer_queue.length(), 1)
  assert_eq(state.follow_up_queue.length(), 0)
  // 没有新回合容器被打开。
  assert_true(state.open_turn_node_id is None)
}

///|
// ── 场景 3：steer 在工具执行中到达（正常竞态，无中断）──
//
// steer 的正常投递时机是 tool.batch.done；到达时它必须好好待在队列里，
// 批次跑完后先投 steer 再开下一步 —— 顺序错了模型会在没看到新话的情况下
// 先跑一次 LLM。
test "steer 在工具执行中入队：batch.done 先投 steer，不开空步" {
  let state = safety_loaded()
  let (state, _) = reduce(state, user("第一句"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(state, llm_done_with_tools(state, "call_1"), 104L)
  let (state, _) = reduce(state, @action.ToolStart(safety_call("call_1")), 105L)
  // 工具还在跑时用户插话：入队，不立即投递。
  let (state, _) = reduce(state, @action.QueueInput(queued("补充一句")), 106L)
  assert_eq(state.steer_queue.length(), 1)
  let (state, _) = reduce(state, @action.ToolResult(safety_result("call_1", false)), 107L)
  let (state, cmds) = reduce(state, @action.ToolBatchDone(1), 108L)
  // steer 优先：先投递它，而不是直接开下一步。
  assert_eq(cmd_names(cmds), ["action:queue.delivered"])
  assert_protocol_legal(state)
}

///|
// ── 场景 4：重复的 toolResult（P1）──
//
// 同一 id 的结果到两次：第二条被忽略。消息序列里一个调用只有一条结果 ——
// 模型看到两条同 id 结果是协议非法。
test "重复 toolResult 被忽略：一个调用恰好一条结果" {
  let state = safety_loaded()
  let (state, _) = reduce(state, user("查一下"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(state, llm_done_with_tools(state, "call_1"), 104L)
  let (state, _) = reduce(state, @action.ToolStart(safety_call("call_1")), 105L)
  let (state, _) = reduce(state, @action.ToolResult(safety_result("call_1", false)), 106L)
  let before = state.messages.length()
  // 过期重发（effect 重试 / 队列抖动）：
  let (state, _) = reduce(state, @action.ToolResult(safety_result("call_1", false)), 107L)
  assert_eq(state.messages.length(), before)
  assert_protocol_legal(state)
}

///|
// ── 场景 5：abort 到达时没有工具在跑、批次只剩收尾 ──
//
// 中断点落在最后一条工具之后：batch.done 仍要收工（树上留停止节点），
// 不依赖 effect 侧的 llm.failed 兜底。
test "abort 落在批次末尾：batch.done 直接收工" {
  let state = safety_loaded()
  let (state, _) = reduce(state, user("查一下"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(state, llm_done_with_tools(state, "call_1"), 104L)
  let (state, _) = reduce(state, @action.ToolStart(safety_call("call_1")), 105L)
  let (state, _) = reduce(state, @action.ToolResult(safety_result("call_1", false)), 106L)
  // 结果已收、batch.done 还没到时按了 Esc：
  let (state, _) = reduce(state, @action.AbortRequest, 107L)
  let (state, cmds) = reduce(state, @action.ToolBatchDone(1), 108L)
  assert_turn_aborted(state)
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  assert_protocol_legal(state)
}

///|
// ── 场景 6：闲时的 abort.request（噪声事件）──
//
// 空闲时收到的中断请求只记标志，什么都不破坏；下一回合开跑时标志被清掉。
test "闲时 abort.request 无害：新回合从干净标志开始" {
  let state = safety_loaded()
  let (state, _) = reduce(state, @action.AbortRequest, 100L)
  assert_true(state.aborted)
  let (state, _) = reduce(state, user("新的话"), 101L)
  // user.message 的迁移清掉标志：这一回合不该被上一按 Esc 误杀。
  assert_false(state.aborted)
  assert_eq(state.phase, @common.Thinking)
}

///|
// ── 场景 7：中断 + followUp 排队 ──
//
// followUp 与 steer 同一条规则：中断后留在队列里，不自动开新回合。
test "中断后 followUp 也不自动投递" {
  let state = safety_loaded()
  let (state, _) = reduce(state, user("第一句"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(state, @action.AbortRequest, 104L)
  let followup : @action.QueuedInputAction = {
    text: "答完再问一句",
    content: [],
    kind: @common.FollowUp,
  }
  let (state, _) = reduce(state, @action.QueueInput(followup), 105L)
  let (state, _) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("半截…")],
        stop_reason: "aborted",
        error_message: None,
        usage: None,
        timestamp: 0L,
      },
      node_id: None,
    }),
    106L,
  )
  let (state, _) = reduce(state, @action.TurnEnd, 107L)
  assert_turn_aborted(state)
  assert_eq(state.follow_up_queue.length(), 1)
}
