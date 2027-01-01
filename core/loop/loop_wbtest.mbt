// 纯函数层的环断言：迁移与接线各自做了什么。
//
// 这些测试不接 effect —— 它们盯的是「表」本身：某个 action 该把状态变成什么、
// 该发哪些 Cmd。真正的整环由 `core/runtime` 的黑盒测试盯。

///|
fn loop_test_state() -> @state.AgentState {
  @state.create_initial_state({
    system_prompt: "你是助手",
    provider_name: "demo",
    model_id: "demo-1",
    thinking_level: "off",
    tool_names: ["read"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-test",
    cwd: "/tmp",
    session_path: "",
    trace: None,
  })
}

///|
fn loop_test_loaded() -> @state.AgentState {
  let state = loop_test_state()
  let (state, _) = reduce(
    state,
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
fn cmd_names(cmds : Array[Cmd]) -> Array[String] {
  let names : Array[String] = []
  for cmd in flatten_cmds(cmds) {
    names.push(
      match cmd {
        Redispatch(action) => "action:" + action.name()
        RunAgent(_) => "run-agent"
        RunTools(calls) => "run-tools:" + calls.length().to_string()
        RunCompact => "run-compact"
        _ => "?"
      },
    )
  }
  names
}

///|
fn user(text : String) -> @action.AgentAction {
  @action.UserMessage({ text, content: [], })
}

///|
test "user.message 只发 turn.start（再发 agent.run 会把模型调两遍）" {
  let state = loop_test_loaded()
  let (next, cmds) = reduce(state, user("查一下"), 100L)
  assert_eq(next.phase, @common.Thinking)
  assert_eq(next.messages.length(), 1)
  assert_true(next.trace_begun)
  // 装载节点在 user 节点之前补上：prompt.base / prompt.tools / model.init。
  assert_eq(cmd_names(cmds), ["action:turn.start"])
  let kinds : Array[@trace.TraceNodeKind] = []
  for id in next.trace.order {
    match next.trace.nodes.get(id) {
      Some(node) => kinds.push(node.kind)
      None => ()
    }
  }
  assert_eq(kinds, [
    @trace.PromptBase,
    @trace.PromptTools,
    @trace.ModelInit,
    @trace.User,
  ])
}

///|
test "turn.start 发 step.start + agent.run；step.start 开容器" {
  let state = loop_test_loaded()
  let (state, _) = reduce(state, user("查一下"), 100L)
  let (state, cmds) = reduce(state, @action.TurnStart, 101L)
  assert_eq(cmd_names(cmds), ["action:step.start", "action:agent.run"])
  assert_eq(state.turn_index, 1)
  assert_true(state.open_turn_node_id is Some(_))
  let (state, cmds) = reduce(state, @action.StepStart, 102L)
  assert_eq(cmd_names(cmds), [])
  assert_eq(state.step_index, 1)
  assert_true(state.open_step_node_id is Some(_))
  assert_true(state.open_llm_node_id is Some(_))
  // step 容器挂在 turn 容器下面。
  let step_id = state.open_step_node_id.unwrap()
  let step = state.trace.nodes.get(step_id).unwrap()
  assert_eq(step.parent_id, state.open_turn_node_id)
}

///|
test "有工具：llm.done 发 runTools，step 保持开着" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("查"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let call : @message.ToolCall = {
    id: "call_1",
    name: "read",
    arguments: "{\"path\":\"a.txt\"}",
  }
  let (state, cmds) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("我看一下"), @message.ToolCallBlock(call)],
        stop_reason: "toolUse",
        error_message: None,
        usage: None,
        timestamp: 104L,
      },
      node_id: None,
    }),
    105L,
  )
  assert_eq(state.phase, @common.CallingTools)
  assert_true(state.open_step_node_id is Some(_))
  assert_eq(state.pending_tool_calls.length(), 1)
  assert_eq(cmd_names(cmds), ["run-tools:1"])
}

///|
test "无工具：llm.done 关 step、相位回 idle，接线发 turn.end" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("说句话"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, cmds) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("说完了")],
        stop_reason: "stop",
        error_message: None,
        usage: None,
        timestamp: 104L,
      },
      node_id: None,
    }),
    105L,
  )
  assert_eq(state.phase, @common.Idle)
  assert_true(state.open_step_node_id is None)
  assert_eq(state.stop_reason, Some(@common.Completed))
  assert_eq(state.turns, 1)
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  let (state, _) = reduce(state, @action.TurnEnd, 106L)
  assert_true(state.open_turn_node_id is None)
  assert_eq(state.turn_steps, 1)
}

///|
test "超时可重试：容器不重开，第二次失败才收工" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("查"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let step_id = state.open_step_node_id.unwrap()
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, cmds) = reduce(
    state,
    @action.LlmFailed({
      error: "request timeout",
      kind: @common.Timeout,
      node_id: None,
      cause: None,
    }),
    104L,
  )
  // 还在同一个容器里重试。
  assert_eq(state.open_step_node_id, Some(step_id))
  assert_eq(state.phase, @common.Thinking)
  assert_true(state.retrying)
  assert_eq(state.llm_attempts, 2)
  assert_eq(cmd_names(cmds), ["action:agent.run"])
  // 第二次失败 = 预算用尽。
  let (state, _) = reduce(state, @action.AgentRun(None), 105L)
  let (state, cmds) = reduce(
    state,
    @action.LlmFailed({
      error: "request timeout",
      kind: @common.Timeout,
      node_id: None,
      cause: None,
    }),
    106L,
  )
  assert_eq(state.phase, @common.Idle)
  assert_eq(state.stop_reason, Some(@common.Errored))
  assert_eq(state.stop_cause, Some(@common.CauseTimeout))
  assert_true(state.open_step_node_id is None)
  assert_true(state.open_turn_node_id is Some(_))
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  // 同一个 step 容器里两个 error 孩子 + 一个 step.end。
  let errors = @trace.children_of(state.trace, Some(step_id)).filter(node => {
    node.kind == @trace.ErrorNode
  })
  assert_eq(errors.length(), 2)
}

///|
test "session.restored：一次性装回 messages / trace / 游标，不重放历史" {
  // 先造一段有历史的状态。
  let (with_history, _) = reduce(loop_test_loaded(), user("第一句"), 100L)
  let messages = with_history.messages
  let trace = with_history.trace
  let tip = trace.tip_id
  let read_tool : @action.PromptToolDefinition = {
    name: "read",
    description: "读",
    parameters: "{\"type\":\"object\"}",
  }
  let grep_tool : @action.PromptToolDefinition = {
    name: "grep",
    description: "搜",
    parameters: "{\"type\":\"object\"}",
  }
  let restored = @action.SessionRestored({
    prompt: { system_prompt: "恢复出来的 prompt", tools: [read_tool], },
    tools: [read_tool, grep_tool],
    model: {
      provider: "other",
      model_id: "other-1",
      thinking_level: "low",
      reasoning: true,
      capabilities: @action.no_capabilities,
      context_window: 2000,
    },
    messages,
    trace,
    persisted_seq: 42,
    usage: @message.zero_usage,
  })
  let (next, cmds) = reduce(loop_test_state(), restored, 200L)
  assert_eq(cmd_names(cmds), [])
  assert_eq(next.phase, @common.Idle)
  assert_eq(next.messages, messages)
  assert_eq(next.trace.order, trace.order)
  assert_eq(next.trace.tip_id, tip)
  assert_eq(next.trace_begun, true)
  assert_eq(next.prompt.system_prompt, "恢复出来的 prompt")
  assert_eq(next.prompt.seeded, true)
  // head 是装载时那批；当前工具集与已声明的那份是恢复文件里的新一批。
  assert_eq(next.prompt.head_tools, Some([read_tool]))
  assert_eq(next.prompt.tools.length(), 2)
  assert_eq(next.prompt.declared_tools.length(), 2)
  assert_eq(next.tool_names.join(","), "read,grep")
  assert_eq(next.model.provider, "other")
  assert_eq(next.model.thinking_level, "low")
  assert_eq(next.provider_name, "other")
  assert_eq(next.thinking_level, "low")
  assert_eq(next.persisted_seq, 42)
  // 下一句用户输入接在历史后面，而不是从空会话开始。
  let (after, _) = reduce(next, user("第二句"), 300L)
  assert_eq(after.messages.length(), messages.length() + 1)
  assert_eq(after.trace.order.length(), trace.order.length() + 1)
}

///|
test "tools.changed：只改当前集；下一次 agent.run 追加一次声明消息" {
  let read_tool : @action.PromptToolDefinition = {
    name: "read",
    description: "读",
    parameters: "{\"type\":\"object\"}",
  }
  let grep_tool : @action.PromptToolDefinition = {
    name: "grep",
    description: "搜",
    parameters: "{\"type\":\"object\"}",
  }
  let (state, _) = reduce(
    loop_test_state(),
    @action.PromptInit({ system_prompt: "你是助手", tools: [read_tool], }),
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
  let (state, _) = reduce(state, user("第一句"), 12L)
  let (changed, cmds) = reduce(
    state,
    @action.ToolsChanged([read_tool, grep_tool]),
    13L,
  )
  assert_eq(cmd_names(cmds), [])
  assert_eq(changed.prompt.tools.length(), 2)
  assert_eq(changed.prompt.head_tools, Some([read_tool]))
  // 还没声明：declared 仍是 head 那一份。
  assert_eq(changed.prompt.declared_tools, [read_tool])
  assert_eq(changed.tool_names.join(","), "read,grep")
  // 请求即将发起：追加一条 system 消息，并更新 declared。
  // 先 StepStart —— 真实流程里它先把 step 容器打开，AgentRun 会走防重入分支。
  let (stepped, _) = reduce(changed, @action.StepStart, 14L)
  let (running, _) = reduce(stepped, @action.AgentRun(None), 15L)
  assert_eq(running.messages.length(), changed.messages.length() + 1)
  match running.messages[running.messages.length() - 1] {
    @message.SystemMsg(part) => {
      assert_eq(part.source, Some("tools.changed"))
      assert_true(part.content.contains("added:"))
      assert_true(part.content.contains("grep"))
    }
    _ => abort("expected a tools.changed system message")
  }
  assert_eq(running.prompt.declared_tools.length(), 2)
  // 第二次 agent.run（重试 / 下一步）不再重复追加。
  let (again, _) = reduce(running, @action.AgentRun(None), 16L)
  assert_eq(again.messages.length(), running.messages.length())
}

///|
test "tools.changed：同名定义变了 → updated，并且 head 不动" {
  let read_v1 : @action.PromptToolDefinition = {
    name: "read",
    description: "读 v1",
    parameters: "{\"type\":\"object\"}",
  }
  let read_v2 : @action.PromptToolDefinition = {
    name: "read",
    description: "读 v2",
    parameters: "{\"type\":\"object\",\"required\":[\"path\"]}",
  }
  let (state, _) = reduce(
    loop_test_state(),
    @action.PromptInit({ system_prompt: "你是助手", tools: [read_v1], }),
    10L,
  )
  let (state, _) = reduce(state, user("第一句"), 12L)
  let (changed, _) = reduce(state, @action.ToolsChanged([read_v2]), 13L)
  assert_eq(changed.prompt.head_tools, Some([read_v1]))
  let (stepped, _) = reduce(changed, @action.StepStart, 13L)
  let (running, _) = reduce(stepped, @action.AgentRun(None), 14L)
  match running.messages[running.messages.length() - 1] {
    @message.SystemMsg(part) =>
      assert_true(part.content.contains("updated: read"))
    _ => abort("expected a tools.changed system message")
  }
}

// ─── 压缩 ────────────────────────────────────────────────────────────────────

///|
fn compact_history() -> Array[@message.Message] {
  [
    @message.user_message("第一问", 1L),
    @message.assistant_message("第一答", "stop", 2L),
    @message.user_message("第二问", 3L),
    @message.assistant_message("第二答", "stop", 4L),
  ]
}

///|
/// 装好历史，并把 keepRecent 调到 1 —— 测试要的是「切点算得对」，
/// 不是「默认参数下历史够不够长」。
fn compact_ready() -> @state.AgentState {
  let loaded = loop_test_loaded()
  let (state, _) = reduce(
    { ..loaded, messages: compact_history(), },
    @action.CompactSettingsChanged({
      enabled: true,
      reserve_tokens: 200,
      keep_recent_tokens: 1,
    }),
    20L,
  )
  state
}

///|
test "compact.request：开 pending 节点、算好切点、发 run-compact" {
  let state = compact_ready()
  let (next, cmds) = reduce(state, @action.CompactRequest(@compact.Manual), 21L)
  assert_true(next.compacting)
  assert_true(next.compact_requested)
  assert_eq(next.compact_reason, Some(@compact.Manual))
  assert_true(next.compact_plan is Some(_))
  assert_eq(cmd_names(cmds), ["run-compact"])
  // pending 节点已经开好了：中途挂掉也能看出「开始压缩了」。
  let node_id = next.open_compact_node_id.unwrap()
  let node = next.trace.nodes.get(node_id).unwrap()
  assert_eq(node.kind, @trace.CompactNode)
  assert_eq(node.status, @trace.Pending)
}

///|
test "compact.request：环还在跑时不压（消息序列会变成非法的）" {
  let state = compact_ready()
  let (running, _) = reduce(state, user("再说一句"), 22L)
  let (next, cmds) = reduce(
    running,
    @action.CompactRequest(@compact.Threshold),
    23L,
  )
  assert_false(next.compacting)
  assert_false(next.compact_requested)
  assert_eq(cmds, [])
}

///|
test "compact.request：压缩中再来一次被挡住，不会跑第二遍 effect" {
  let state = compact_ready()
  let (running, _) = reduce(state, @action.CompactRequest(@compact.Manual), 21L)
  let (next, cmds) = reduce(
    running,
    @action.CompactRequest(@compact.Manual),
    22L,
  )
  assert_true(next.compacting)
  assert_false(next.compact_requested)
  assert_eq(cmds, [])
}

///|
test "compact.done：整份换掉 messages，节点闭合并推进 tip" {
  let state = compact_ready()
  let (running, _) = reduce(state, @action.CompactRequest(@compact.Manual), 21L)
  let node_id = running.open_compact_node_id.unwrap()
  let summary = @compact.build_summary_message("压缩后的摘要", 100, 22L)
  let (next, cmds) = reduce(
    running,
    @action.CompactDone({
      messages: [summary],
      summary: "压缩后的摘要",
      tokens_before: 100,
      summarized_count: 3,
      kept_count: 1,
      usage: Some({
        input_tokens: 10,
        cache_read_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens: 5,
        reasoning_tokens: 0,
        total_tokens: 15,
        cost_total: 0.5,
      }),
    }),
    22L,
  )
  assert_eq(cmds, [])
  assert_false(next.compacting)
  assert_eq(next.messages.length(), 1)
  assert_true(@compact.is_summary_message(next.messages[0]))
  // compact 节点推进 tip：之后的历史是从摘要开始长出来的。
  assert_eq(next.trace.tip_id, Some(node_id))
  let node = next.trace.nodes.get(node_id).unwrap()
  assert_eq(node.status, @trace.Ok)
  assert_true(node.label.contains("3 条 → 1 条"))
  assert_eq(next.last_compaction.unwrap().reason, @compact.Manual)
  assert_eq(next.compaction_epoch, 1)
  // 摘要花掉的 token 记进累计用量（session_usage）与末步（usage）。
  assert_eq(next.session_usage.total_tokens, 15)
  assert_eq(next.usage.unwrap().total_tokens, 15)
  // 摘要调用用量写进 last_compaction，供落盘器写进 compact 记录。
  assert_eq(
    next.last_compaction.unwrap().usage,
    Some({
      input_tokens: 10,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      output_tokens: 5,
      reasoning_tokens: 0,
      total_tokens: 15,
      cost_total: 0.5,
    }),
  )
  // 压缩不改「上一轮为什么停」。
  assert_eq(next.stop_cause, None)
}

// ─── session_usage 累计（#77） ───

///|
/// 两条 LlmDone 的 usage 全分量相加进 session_usage；usage（末步）= 最后一条。
fn llm_done_usage(
  input : Int32,
  cache_read : Int32,
  output : Int32,
  reasoning : Int32,
  cost : Double,
  stop_reason : String,
  timestamp : Int64,
) -> @action.AgentAction {
  @action.LlmDone({
    message: {
      content: [@message.Text("答")],
      stop_reason,
      error_message: None,
      usage: Some({
        input_tokens: input,
        cache_read_tokens: cache_read,
        cache_creation_tokens: 0,
        output_tokens: output,
        reasoning_tokens: reasoning,
        total_tokens: input + cache_read + output,
        cost_total: cost,
      }),
      timestamp,
    },
    node_id: None,
  })
}

///|
test "session_usage：两条 LlmDone 全分量相加，usage 是末步（T-L1）" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("查"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  // 第一步：带工具 → CallingTools。
  let call : @message.ToolCall = { id: "call_1", name: "read", arguments: "{}" }
  let (state, _) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("看一下"), @message.ToolCallBlock(call)],
        stop_reason: "toolUse",
        error_message: None,
        usage: Some({
          input_tokens: 10,
          cache_read_tokens: 0,
          cache_creation_tokens: 0,
          output_tokens: 5,
          reasoning_tokens: 1,
          total_tokens: 15,
          cost_total: 0.5,
        }),
        timestamp: 104L,
      },
      node_id: None,
    }),
    105L,
  )
  assert_eq(state.phase, @common.CallingTools)
  // 工具批次收尾回 Thinking，第二条 LlmDone（§1.4 的 7451 in (+7296 cache)）。
  let (state, _) = reduce(
    state,
    @action.ToolResult({
      tool_call_id: "call_1",
      tool_name: "read",
      content: [@message.Text("内容")],
      is_error: false,
      timestamp: 106L,
    }),
    107L,
  )
  let (state, _) = reduce(state, @action.ToolBatchDone(1), 108L)
  let (state, _) = reduce(state, @action.AgentRun(None), 109L)
  let (state, _) = reduce(
    state,
    llm_done_usage(104, 7296, 23, 2, 0.001, "stop", 110L),
    111L,
  )
  // 累计 = 10+104 / 0+7296 / 5+23 / 1+2 / 15+7423 / 0.5+0.001。
  assert_eq(state.session_usage.input_tokens, 114)
  assert_eq(state.session_usage.cache_read_tokens, 7296)
  assert_eq(state.session_usage.output_tokens, 28)
  assert_eq(state.session_usage.reasoning_tokens, 3)
  assert_eq(state.session_usage.total_tokens, 7438)
  assert_eq(state.session_usage.cost_total, 0.501)
  // 末步 = 第二条的 usage。
  let last = state.usage.unwrap()
  assert_eq(last.input_tokens, 104)
  assert_eq(last.cache_read_tokens, 7296)
  assert_eq(last.output_tokens, 23)
}

///|
test "session_usage：恢复带回历史，后续 LlmDone 在其上累加（T-L3）" {
  let state = loop_test_state()
  let messages : Array[@message.Message] = [@message.user_message("旧", 1L)]
  let (state, _) = reduce(
    state,
    @action.SessionRestored({
      prompt: { system_prompt: "你是助手", tools: [], },
      tools: [],
      model: {
        provider: "demo",
        model_id: "demo-1",
        thinking_level: "off",
        reasoning: false,
        capabilities: @action.no_capabilities,
        context_window: 1000,
      },
      messages,
      trace: state.trace,
      persisted_seq: 0,
      usage: {
        input_tokens: 1000,
        cache_read_tokens: 200,
        cache_creation_tokens: 0,
        output_tokens: 100,
        reasoning_tokens: 10,
        total_tokens: 1300,
        cost_total: 0.3,
      },
    }),
    100L,
  )
  // 恢复后累计 = 文件带回的值；末步还是 None（本进程没调过模型）。
  assert_eq(state.session_usage.input_tokens, 1000)
  assert_eq(state.session_usage.cost_total, 0.3)
  assert_true(state.usage is None)
  // 继续跑一条：累计在历史上加。
  let (state, _) = reduce(state, user("新话"), 101L)
  let (state, _) = reduce(state, @action.TurnStart, 102L)
  let (state, _) = reduce(state, @action.StepStart, 103L)
  let (state, _) = reduce(state, @action.AgentRun(None), 104L)
  let (state, _) = reduce(
    state,
    llm_done_usage(10, 0, 5, 0, 0.01, "stop", 105L),
    106L,
  )
  assert_eq(state.session_usage.input_tokens, 1010)
  assert_eq(state.session_usage.output_tokens, 105)
  assert_eq(state.session_usage.cost_total, 0.31)
}

///|
test "session_usage：ConversationReset 归零（T-L4）" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("查"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(
    state,
    llm_done_usage(10, 0, 5, 0, 0.5, "stop", 104L),
    105L,
  )
  assert_eq(state.session_usage.input_tokens, 10)
  let (reset, _) = reduce(
    state,
    @action.ConversationReset({ session_id: None, session_path: None }),
    106L,
  )
  assert_eq(reset.session_usage, @message.zero_usage)
  assert_true(reset.usage is None)
}

///|
test "session_usage：aborted 带账也累计，last_context_tokens 跳过它（T-L5）" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("查"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let (state, _) = reduce(
    state,
    llm_done_usage(500, 0, 50, 0, 0.4, "aborted", 104L),
    105L,
  )
  // token 已被上游计费：aborted 也进累计。
  assert_eq(state.session_usage.input_tokens, 500)
  assert_eq(state.session_usage.output_tokens, 50)
  // 压缩阈值口径不变：aborted 那轮不算上下文占用。
  assert_eq(@compact.last_context_tokens(state.messages), None)
}

///|
test "session_usage：CallingTools 相位迟到的 LlmDone 不入账（T-L6）" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("查"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  let call : @message.ToolCall = { id: "call_1", name: "read", arguments: "{}" }
  let (state, _) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.ToolCallBlock(call)],
        stop_reason: "toolUse",
        error_message: None,
        usage: Some({
          input_tokens: 10,
          cache_read_tokens: 0,
          cache_creation_tokens: 0,
          output_tokens: 5,
          reasoning_tokens: 0,
          total_tokens: 15,
          cost_total: 0.5,
        }),
        timestamp: 104L,
      },
      node_id: None,
    }),
    105L,
  )
  assert_eq(state.phase, @common.CallingTools)
  // 过期 done（abort 后迟到 / 旧响应重放）：整条被相位守卫丢弃。
  let (next, _) = reduce(
    state,
    llm_done_usage(999, 0, 999, 0, 9.9, "stop", 106L),
    107L,
  )
  // 状态原样（相位守卫丢弃整条 action，不入账）。
  assert_eq(next.session_usage.input_tokens, 10)
  assert_eq(next.session_usage.output_tokens, 5)
  assert_eq(next.session_usage.cost_total, 0.5)
  assert_eq(next.phase, @common.CallingTools)
}

///|
test "compact.failed：对话一个字不动，但失败要留在树上" {
  let state = compact_ready()
  let (running, _) = reduce(state, @action.CompactRequest(@compact.Manual), 21L)
  let before = running.messages.copy()
  let node_id = running.open_compact_node_id.unwrap()
  let (next, _) = reduce(
    running,
    @action.CompactFailed({ error: "摘要被 token 上限截断", }),
    22L,
  )
  assert_false(next.compacting)
  assert_eq(next.messages.length(), before.length())
  assert_eq(next.messages[0], before[0])
  assert_eq(next.stop_cause, Some(@common.CauseCompactError))
  assert_true(next.error.unwrap().contains("截断"))
  let node = next.trace.nodes.get(node_id).unwrap()
  assert_eq(node.status, @trace.Errored)
  // 失败节点挂在 compact 节点下面，树上能看出是哪一步失败的。
  let error_node = next.trace.nodes.get(next.error_node_id.unwrap()).unwrap()
  assert_eq(error_node.parent_id, Some(node_id))
  assert_eq(error_node.kind, @trace.ErrorNode)
}

///|
test "compact.request：没什么可压时回一条 0 条 → N 条的 done，而不是静默" {
  let state = {
    ..loop_test_loaded(),
    messages: [@message.user_message("只有一问", 1L)],
  }
  let (running, cmds) = reduce(
    state,
    @action.CompactRequest(@compact.Manual),
    21L,
  )
  assert_true(running.compacting)
  assert_eq(cmd_names(cmds), ["action:compact.done"])
  let (next, _) = reduce(
    running,
    @action.CompactDone({
      messages: running.messages,
      summary: "",
      tokens_before: 0,
      summarized_count: 0,
      kept_count: running.messages.length(),
      usage: None,
    }),
    22L,
  )
  assert_false(next.compacting)
  assert_eq(next.messages.length(), 1)
  assert_eq(next.last_compaction.unwrap().summarized_count, 0)
  // 没有换历史，epoch 不动（落盘器不该重写历史）。
  assert_eq(next.compaction_epoch, 0)
  let label = next.trace.nodes
    .get(next.trace.order[next.trace.order.length() - 1])
    .unwrap().label
  assert_true(label.contains("没什么可压"))
}

///|
test "decide_compaction：手动不看 enabled，阈值看占用，溢出看错误文案" {
  let state = compact_ready()
  // 关掉自动：手动仍然该压。
  let disabled = {
    ..state,
    compact_settings: {
      enabled: false,
      reserve_tokens: 200,
      keep_recent_tokens: 1,
    },
  }
  let manual = decide_compaction(disabled, true)
  assert_true(manual.should)
  assert_eq(manual.reason, Some(@compact.Manual))
  assert_false(decide_compaction(disabled, false).should)
  // 阈值：窗口 1000，reserve 夹到 200 → 占用超过 800 就该压。
  let assistant : @message.Message = @message.AssistantMsg({
    content: [@message.Text("答")],
    stop_reason: "stop",
    error_message: None,
    usage: Some({
      input_tokens: 600,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      output_tokens: 300,
      reasoning_tokens: 0,
      total_tokens: 900,
      cost_total: 0.0,
    }),
    timestamp: 0L,
  })
  let filled = {
    ..state,
    messages: [@message.user_message("问", 0L), assistant],
  }
  let threshold = decide_compaction(filled, false)
  assert_true(threshold.should)
  assert_eq(threshold.reason, Some(@compact.Threshold))
  assert_eq(threshold.context_tokens, Some(900))
  // 溢出：provider 的报错文案就够判了（不必等 usage 露馅）。
  let overflowed = {
    ..state,
    error: Some("This model's maximum context length is 4096 tokens"),
  }
  let overflow = decide_compaction(overflowed, false)
  assert_true(overflow.should)
  assert_eq(overflow.reason, Some(@compact.Overflow))
}

///|
test "steer 在回合结束时也要投递（模型没调工具、直接说完那条路）" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("写点什么"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  // 生成中敲一句 steer：进队列，本回合继续跑。
  let (state, _) = reduce(
    state,
    @action.QueueInput({
      text: "顺便说一句",
      content: [],
      kind: @common.Steer,
    }),
    104L,
  )
  assert_eq(state.steer_queue.length(), 1)
  assert_eq(state.phase, @common.Thinking)
  // 模型直接说完（没有工具批次）→ llm.done 关 step、idle。
  let (state, cmds) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("说完了")],
        stop_reason: "stop",
        error_message: None,
        usage: None,
        timestamp: 105L,
      },
      node_id: None,
    }),
    106L,
  )
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  // turn.end 必须把 steer 投递出去并开新回合 —— 否则它永远卡在队列里。
  let (state, _) = reduce(state, @action.TurnEnd, 107L)
  assert_eq(state.steer_queue.length(), 0)
  assert_eq(state.phase, @common.Thinking)
  assert_true(state.open_turn_node_id is Some(_))
  assert_eq(state.turn_index, 2)
  match state.messages[state.messages.length() - 1] {
    @message.UserMsg(part) =>
      assert_eq(@message.contents_text(part.content), "顺便说一句")
    _ => abort("expected the steer message at the tail")
  }
}

///|
/// obs-1（R7 观察 O1）：provider 以 stop_reason=aborted 交回半截消息、而
/// AbortRequest 还没归约（泵卡在在跑的 effect 上，/api/abort 只能把它排进
/// 队列）时，turn.end 不得把排队的 steer 投成新回合 —— 与「中断时不投」
/// 相悖。修后 llm.done(aborted) 把中止记进 state，turn.end 走「中断不投」
/// 分支，队列原封不动。
test "llm.done(aborted) 记入中止标志：turn.end 不投排队 steer（obs-1）" {
  let state = loop_test_state()
  let (state, _) = reduce(state, user("写点什么"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  let (state, _) = reduce(state, @action.AgentRun(None), 103L)
  // 生成中敲一句 steer（还没投递），没有归约任何 AbortRequest。
  let (state, _) = reduce(
    state,
    @action.QueueInput({
      text: "中断前插的话",
      content: [],
      kind: @common.Steer,
    }),
    104L,
  )
  assert_eq(state.steer_queue.length(), 1)
  assert_false(state.aborted)
  // provider 轮询到中断，把半截消息以 stop_reason=aborted 交回来。
  let (state, cmds) = reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("半截")],
        stop_reason: "aborted",
        error_message: None,
        usage: None,
        timestamp: 105L,
      },
      node_id: None,
    }),
    106L,
  )
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  // 中止标志已在 llm.done 里置真（修前这里还是 false）。
  assert_true(state.aborted)
  // turn.end 走「中断时不投」分支：steer 留在队列里，不开新回合。
  let (state, _) = reduce(state, @action.TurnEnd, 107L)
  assert_eq(state.steer_queue.length(), 1)
  assert_eq(state.turn_index, 1)
  assert_eq(state.phase, @common.Idle)
  assert_true(state.open_turn_node_id is None)
}

///|
test "UI 事件只改 state.ui，trace / 相位 / messages 一个字不动" {
  let state = loop_test_loaded()
  let (state, cmds) = reduce(state, user("查一下"), 100L)
  let nodes_before = state.trace.order.length()
  let messages_before = state.messages.length()
  assert_eq(cmd_names(cmds), ["action:turn.start"])
  // 翻页、滚动、展开、面板：接线一律不发 Cmd。
  let events : Array[@action.UiAction] = [
    @action.PageToggled,
    @action.Scrolled(@action.UiTrace, 40),
    @action.ExpandToggled,
    @action.PickerMoved(3),
    @action.ScrollEnd(@action.UiChat),
  ]
  let mut current = state
  for event in events {
    let (next, event_cmds) = reduce(current, @action.Ui(event), 101L)
    assert_eq(event_cmds, [])
    // 树上不开节点：落盘器按树写，树上没有的东西写不出来。
    assert_eq(next.trace.order.length(), nodes_before)
    assert_eq(next.messages.length(), messages_before)
    current = next
  }
  assert_eq(current.ui.page, @action.UiTrace)
  assert_true(current.ui.trace_scroll > 0)
  assert_true(current.ui.expanded)
  assert_eq(current.phase, @common.Thinking)
}

///|
test "UI 事件：翻页 / 滚动语义与旧实现一致（0 = 跟随底部，Home 到顶）" {
  let state = loop_test_loaded()
  let (state, _) = reduce(
    state,
    @action.Ui(@action.Scrolled(@action.UiChat, 30)),
    100L,
  )
  assert_eq(state.ui.chat_scroll, 30)
  // 往下翻不许越过底部。
  let (state, _) = reduce(
    state,
    @action.Ui(@action.Scrolled(@action.UiChat, -100)),
    101L,
  )
  assert_eq(state.ui.chat_scroll, 0)
  let (state, _) = reduce(
    state,
    @action.Ui(@action.ScrollHome(@action.UiChat)),
    102L,
  )
  assert_true(state.ui.chat_scroll > 1000)
  // 两页的滚动各自独立。
  let (_, _) = reduce(
    state,
    @action.Ui(@action.Scrolled(@action.UiTrace, 5)),
    103L,
  )
  let (state, _) = reduce(
    state,
    @action.Ui(@action.ScrollEnd(@action.UiChat)),
    104L,
  )
  assert_eq(state.ui.chat_scroll, 0)
  assert_eq(state.ui.page, @action.UiChat)
  let (state, _) = reduce(state, @action.Ui(@action.PageToggled), 105L)
  assert_eq(state.ui.page, @action.UiTrace)
}

///|
test "UI 面板：打开、移动越界夹回、关闭；没开面板时移动是空操作" {
  let state = loop_test_loaded()
  let items : Array[@action.UiPickerItem] = [
    {
      label: "a",
      detail: "",
      provider: "p",
      model_id: "m1",
      level: "",
      path: "",
    },
    {
      label: "b",
      detail: "",
      provider: "p",
      model_id: "m2",
      level: "",
      path: "",
    },
  ]
  let (state, _) = reduce(
    state,
    @action.Ui(
      @action.PickerOpened({
        kind: @action.ModelPicker,
        title: "选择模型",
        items,
        selected: 0,
      }),
    ),
    100L,
  )
  assert_eq(state.ui.picker.unwrap().selected, 0)
  let (_, _) = reduce(state, @action.Ui(@action.PickerMoved(1)), 101L)
  let (state, _) = reduce(state, @action.Ui(@action.PickerMoved(1)), 102L)
  // 只有两条：再往下也夹在最后一条上。
  assert_eq(state.ui.picker.unwrap().selected, 1)
  let (state, _) = reduce(state, @action.Ui(@action.PickerMoved(-99)), 103L)
  assert_eq(state.ui.picker.unwrap().selected, 0)
  // Home / End 传极大值：先比较后相加，不在 Int32 上溢出。
  let (state, _) = reduce(
    state,
    @action.Ui(@action.PickerMoved(2147483647)),
    104L,
  )
  assert_eq(state.ui.picker.unwrap().selected, 1)
  let (state, _) = reduce(
    state,
    @action.Ui(@action.PickerMoved(-2147483647)),
    105L,
  )
  assert_eq(state.ui.picker.unwrap().selected, 0)
  let (state, _) = reduce(state, @action.Ui(@action.PickerClosed), 106L)
  assert_true(state.ui.picker is None)
  let (state, _) = reduce(state, @action.Ui(@action.PickerMoved(1)), 107L)
  assert_true(state.ui.picker is None)
}

///|
test "SessionRestored 保留页与折叠，滚动与面板归零" {
  let state = loop_test_loaded()
  let (state, _) = reduce(
    state,
    @action.Ui(
      @action.PickerOpened({
        kind: @action.ThinkingPicker,
        title: "思考级别",
        items: [],
        selected: 0,
      }),
    ),
    100L,
  )
  let (state, _) = reduce(state, @action.Ui(@action.PageToggled), 101L)
  let (state, _) = reduce(
    state,
    @action.Ui(@action.Scrolled(@action.UiTrace, 9)),
    102L,
  )
  let (restored, _) = reduce(
    state,
    @action.SessionRestored({
      prompt: { system_prompt: "你是助手", tools: [], },
      tools: [],
      model: {
        provider: "demo",
        model_id: "demo-1",
        thinking_level: "off",
        reasoning: false,
        capabilities: @action.no_capabilities,
        context_window: 1000,
      },
      messages: [@message.user_message("旧会话", 1L)],
      trace: state.trace,
      persisted_seq: 0,
      usage: @message.zero_usage,
    }),
    103L,
  )
  assert_eq(restored.ui.page, @action.UiTrace)
  assert_eq(restored.ui.chat_scroll, 0)
  assert_eq(restored.ui.trace_scroll, 0)
  assert_true(restored.ui.picker is None)
}

///|
/// R8-m3：QueueClear 不再无声蒸发 —— 每条排队输入落一个 Aborted 轨迹节点
/// （全文进 detail、不进 messages、不发 Cmd），队列清空；空队列是纯 no-op。
test "queue.clear 清队留痕：排队输入全文进轨迹，不进 messages" {
  let state = loop_test_loaded()
  // 回合在跑（phase ≠ idle）时入队的输入才会进两条队列。
  let (state, _) = reduce(state, user("先跑起来的回合"), 20L)
  let (state, _) = reduce(
    state,
    @action.QueueInput({ text: "排队 steer 的话", content: [], kind: @common.Steer }),
    21L,
  )
  let (state, _) = reduce(
    state,
    @action.QueueInput({
      text: "排队 followUp 的话",
      content: [],
      kind: @common.FollowUp,
    }),
    22L,
  )
  assert_eq(state.steer_queue.length(), 1)
  assert_eq(state.follow_up_queue.length(), 1)
  let messages_before = state.messages.length()
  let nodes_before = state.trace.order.length()
  let (next, cmds) = reduce(state, @action.QueueClear, 23L)
  assert_eq(cmd_names(cmds).length(), 0)
  assert_eq(next.steer_queue.length(), 0)
  assert_eq(next.follow_up_queue.length(), 0)
  // 不进 messages：这两句从没发给模型，resume 时不能凭空出现在上下文里。
  assert_eq(next.messages.length(), messages_before)
  // 恰好两个新节点，都是 Aborted 的 user 节点，detail 是全文。
  assert_eq(next.trace.order.length(), nodes_before + 2)
  let seen : Array[String] = []
  for id in next.trace.order {
    match next.trace.nodes.get(id) {
      Some(node) =>
        if node.status == @trace.Aborted && node.kind == @trace.User {
          match node.detail {
            Some(detail) => seen.push(detail)
            None => ()
          }
          assert_true(@trace.meta_get(node, "undelivered") == Some("true"))
        }
      None => ()
    }
  }
  assert_eq(seen.length(), 2)
  assert_true(seen.contains("排队 steer 的话"))
  assert_true(seen.contains("排队 followUp 的话"))
  // 空队列：no-op，不落节点（返回同一 state）。
  let (empty, cmds2) = reduce(next, @action.QueueClear, 24L)
  assert_eq(cmds2.length(), 0)
  assert_eq(empty.trace.order.length(), next.trace.order.length())
}

///|
/// W3：空闲 0ms 双发的第二条 —— 两条 UserMessage 都在泵归约第一条之前入队，
/// 第二条归约时相位已是 Thinking。修前相位守卫原样返回：messages / 轨迹 /
/// 文件都没有它，SSE 却照发 user、HTTP 照回 ok。修后与 QueueInput 的在跑
/// 分支同形按 steer 排队，由 tool.batch.done / turn.end 续投。
test "W3 user.message 回合在跑时按 steer 排队，不再被相位守卫静默丢弃" {
  let state = loop_test_loaded()
  let (state, _) = reduce(state, user("双发第一条"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  assert_true(state.open_turn_node_id is Some(_))
  // 第二条到达时回合已在跑：按 steer 排队（修前：原样返回，蒸发）。
  let (next, cmds) = reduce(state, user("双发第二条"), 103L)
  assert_eq(next.steer_queue.length(), 1)
  assert_eq(next.steer_queue[0].text, "双发第二条")
  // 不直接进 messages：由投递时刻统一补（与 QueueInput 在跑分支同形）。
  assert_eq(next.messages.length(), 1)
  // 接线发出的 turn.start redispatch 被防重入守卫挡住，不多开回合。
  assert_eq(cmd_names(cmds), ["action:turn.start"])
  let (after, _) = reduce(next, @action.TurnStart, 104L)
  assert_eq(state_fingerprint(after), state_fingerprint(next))
  // 模型说完 → turn.end 投递 steer、开第二回合。
  let (state, _) = reduce(
    next,
    @action.LlmDone({
      message: {
        content: [@message.Text("第一答")],
        stop_reason: "stop",
        error_message: None,
        usage: None,
        timestamp: 105L,
      },
      node_id: None,
    }),
    106L,
  )
  let (state, _) = reduce(state, @action.TurnEnd, 107L)
  assert_eq(state.steer_queue.length(), 0)
  assert_eq(state.turn_index, 2)
  // u1、a1、投递进来的 u2 —— 尾部无半截调用，repair 是 no-op。
  assert_eq(state.messages.length(), 3)
  match state.messages[state.messages.length() - 1] {
    @message.UserMsg(part) =>
      assert_eq(@message.contents_text(part.content), "双发第二条")
    _ => abort("expected the queued second send at the tail")
  }
}

///|
/// W3 守卫不扩大：压缩中（compacting）的拒收语义不变 —— 压缩会整份换掉
/// messages，先进去的话会被连同换掉。
test "W3 compacting 拒收语义不变：压缩中的 user.message 仍被拒收" {
  let state = { ..loop_test_loaded(), compacting: true }
  let (next, _) = reduce(state, user("压缩中的话"), 100L)
  assert_eq(next.steer_queue.length(), 0)
  assert_eq(next.messages.length(), 0)
  assert_eq(next.trace.order.length(), state.trace.order.length())
}

///|
/// W3 连带锁死：僵尸收口的投递也要修尾 —— 工具批次在跑时一条迟到的重复
/// llm.done 被相位守卫拒收，但接线仍发 turn.end；此刻排队 steer / 双发第二
/// 条会被投递成新回合。上一回合的半截调用必须补「工具没返回结果」，
/// 否则下一轮请求就是非法消息序列（mc 深挖路径 P-Idle）。
test "W3 僵尸收口投递：半截工具调用补结果再开新回合" {
  let state = loop_test_loaded()
  let (state, _) = reduce(state, user("第一问"), 100L)
  let (state, _) = reduce(state, @action.TurnStart, 101L)
  let (state, _) = reduce(state, @action.StepStart, 102L)
  // 带工具调用的回复 → calling-tools，工具批次在跑（effect 被 mc/测试丢掉
  // 的形状 = 批次被打断）。
  let (state, _) = reduce(
    state,
    mc_llm_done(
      [@message.Text("t"), @message.ToolCallBlock(mc_tool_call("c1"))],
      "toolUse",
    ),
    103L,
  )
  assert_eq(state.phase, @common.CallingTools)
  assert_eq(state.pending_tool_calls.length(), 1)
  // 排队 steer（或 W3 的双发第二条，同形）。
  let (state, _) = reduce(
    state,
    @action.QueueInput({
      text: "排队的话",
      content: [],
      kind: @common.Steer,
    }),
    104L,
  )
  // 迟到的重复 llm.done：被拒收，但接线仍发 turn.end → 僵尸收口 + 投递。
  let (state, cmds) = reduce(
    state,
    mc_llm_done([@message.Text("done")], "stop"),
    105L,
  )
  // 相位守卫拒收了这条过期响应（状态原样），接线仍发 turn.end。
  assert_eq(cmd_names(cmds), ["action:turn.end"])
  let (state, _) = reduce(state, @action.TurnEnd, 105L)
  // 新回合开了，半截调用补上了失败结果，steer 已投。
  assert_eq(state.turn_index, 2)
  assert_eq(state.steer_queue.length(), 0)
  assert_eq(state.phase, @common.Thinking)
  match state.messages[2] {
    @message.ToolResultMsg(result) => {
      assert_eq(result.tool_call_id, "c1")
      assert_true(result.is_error)
    }
    _ => abort("expected the synthesized repair result at index 2")
  }
  match state.messages[3] {
    @message.UserMsg(part) =>
      assert_eq(@message.contents_text(part.content), "排队的话")
    _ => abort("expected the delivered input at index 3")
  }
  // 整环收工后 idle：无任何 async safety 违规（含 P-Idle 配对面）。
  let (state, _) = reduce(
    state,
    mc_llm_done([@message.Text("第二答")], "stop"),
    106L,
  )
  let (state, _) = reduce(state, @action.TurnEnd, 107L)
  assert_true(state.phase == @common.Idle)
  assert_eq(async_safety_violations(state), [])
}
