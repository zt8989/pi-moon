// 有限深度穷举 —— 场景语料之外的机器验证。
//
// 从「装载完成」的初始状态出发，按一个固定字母表枚举全部 action 序列
// （带状态指纹去重），断言**每个可达状态**都满足 async_safety_violations
// 为空。场景测试只覆盖人想到的竞态；这里覆盖的是「深度 N 以内所有可达的
// 竞态」，vHarness 语境下相当于 bounded model checking 的廉价替身。
//
// 两层穷举：
//   - 全字母表（21 条 action）× 深度 3：广撒网，验证 reducer 的守卫；
//   - 中断相关子集（8 条）× 深度 5：abort 路径的定向深挖。

///|
fn mc_seed() -> @state.AgentState {
  @state.create_initial_state({
    system_prompt: "你是助手",
    provider_name: "demo",
    model_id: "demo-1",
    thinking_level: "off",
    tool_names: ["read"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-mc",
    cwd: "/tmp",
    session_path: "",
    trace: None,
  })
}

///|
fn mc_loaded() -> @state.AgentState {
  let (state, _) = reduce(
    mc_seed(),
    @action.PromptInit({ system_prompt: "你是助手", tools: [], }),
    1L,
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
    2L,
  )
  state
}

///|
fn mc_tool_call(id : String) -> @message.ToolCall {
  { id, name: "read", arguments: "{}", }
}

///|
fn mc_tool_result(id : String, is_error : Bool) -> @message.ToolResultPart {
  {
    tool_call_id: id,
    tool_name: "read",
    content: [@message.Text(if is_error { "失败" } else { "内容" })],
    is_error,
    timestamp: 0L,
  }
}

///|
fn mc_llm_done(
  blocks : Array[@message.Content],
  stop : String,
) -> @action.AgentAction {
  @action.LlmDone({
    message: {
      content: blocks,
      stop_reason: stop,
      error_message: None,
      usage: None,
      timestamp: 0L,
    },
    node_id: None,
  })
}

///|
fn mc_failed(kind : @common.LlmErrorKind) -> @action.AgentAction {
  @action.LlmFailed({
    error: kind.name(),
    kind,
    node_id: None,
    cause: None,
  })
}

///|
/// 全字母表：守卫在 reducer 里，条件不满足时 action 被忽略 ——
/// 这正是要验证的对象之一（噪声注入不得破坏性质）。
fn mc_alphabet() -> Array[@action.AgentAction] {
  [
    @action.UserMessage({ text: "m", content: [], }),
    mc_llm_done(
      [@message.Text("t"), @message.ToolCallBlock(mc_tool_call("c1"))],
      "toolUse",
    ),
    mc_llm_done([@message.Text("done")], "stop"),
    mc_llm_done([@message.Text("半截")], "aborted"),
    mc_failed(@common.Aborted),
    mc_failed(@common.Timeout),
    @action.LlmGiveup({
      error: "net",
      kind: @common.Network,
      node_id: None,
      cause: None,
    }),
    @action.ToolResult(mc_tool_result("c1", false)),
    @action.ToolResult(mc_tool_result("c1", true)),
    @action.ToolResult(mc_tool_result("zz", false)),
    @action.ToolBatchDone(1),
    @action.AbortRequest,
    @action.QueueInput({ text: "s", content: [], kind: @common.Steer, }),
    @action.QueueInput({
      text: "f",
      content: [],
      kind: @common.FollowUp,
    }),
    @action.TurnStart,
    @action.TurnContinue,
    @action.CompactRequest(@compact.Manual),
    @action.StepStart,
    @action.AgentRun(None),
    @action.TurnEnd,
    @action.ToolStart(mc_tool_call("c1")),
  ]
}

///|
/// 中断相关子集：abort / 工具收尾 / 队列的定向深挖。
fn mc_abort_alphabet() -> Array[@action.AgentAction] {
  [
    @action.UserMessage({ text: "m", content: [], }),
    mc_llm_done(
      [@message.Text("t"), @message.ToolCallBlock(mc_tool_call("c1"))],
      "toolUse",
    ),
    mc_llm_done([@message.Text("done")], "stop"),
    @action.ToolResult(mc_tool_result("c1", false)),
    @action.ToolBatchDone(1),
    @action.AbortRequest,
    @action.QueueInput({ text: "s", content: [], kind: @common.Steer, }),
    @action.TurnEnd,
  ]
}

///|
/// DFS：从 state 出发枚举剩余深度的全部序列；指纹见过的状态剪枝。
/// 每个可达状态都断言无性质违规。违规立即 fail（信息里带路径）。
fn mc_dfs(
  state : @state.AgentState,
  alphabet : Array[@action.AgentAction],
  depth : Int,
  visited : @hashmap.HashMap[String, Bool],
  path : Array[String],
  failures : @ref.Ref[Array[String]],
) -> Unit {
  let violations = async_safety_violations(state)
  if not(violations.is_empty()) {
    // 收集而不是 abort：abort 会杀掉整个测试进程，其他测试也没法跑。
    let mut trail = ""
    for step in path {
      trail = trail + step + " → "
    }
    failures.val.push(
      "路径：" +
      trail +
      "phase=" +
      state.phase.name() +
      "\n    " +
      violations.join("\n    "),
    )
    return
  }
  if depth == 0 {
    return
  }
  let fp = state_fingerprint(state)
  if visited.contains(fp) {
    return
  }
  visited.set(fp, true)
  for action in alphabet {
    let next = mc_pump(state, action)
    path.push(action.name())
    mc_dfs(next, alphabet, depth - 1, visited, path, failures)
    let _ = path.remove(path.length() - 1)
  }
}

///|
test "模型检查：全字母表深度 3，每个可达状态满足 async safety" {
  let visited : @hashmap.HashMap[String, Bool] = @hashmap.HashMap::new()
  let failures : @ref.Ref[Array[String]] = @ref.Ref([])
  mc_dfs(mc_loaded(), mc_alphabet(), 3, visited, [], failures)
  // 去重后仍应覆盖了可观的状态量 —— 否则说明字母表/种子有问题，穷举空转。
  // 覆盖量下限只是穷举空转的哨兵（内核守卫严密后可达空间收缩是正常现象）。
  assert_true(visited.length() > 10)
  for failure in failures.val {
    println("MC-FAIL " + failure)
  }
  assert_eq(failures.val, [])
}

///|
test "模型检查：中断子集深度 5，abort 路径定向深挖" {
  let visited : @hashmap.HashMap[String, Bool] = @hashmap.HashMap::new()
  let failures : @ref.Ref[Array[String]] = @ref.Ref([])
  mc_dfs(mc_loaded(), mc_abort_alphabet(), 5, visited, [], failures)
  assert_true(visited.length() > 10)
  for failure in failures.val {
    println("MC-FAIL " + failure)
  }
  assert_eq(failures.val, [])
}
///|
/// 与运行时一致的「一步」：归约 + 摊平接线命令 + 立即递归执行
/// `Redispatch`（effect 命令不跑 —— 那是环境，由字母表里的 LlmDone /
/// ToolResult 等 action 模拟宿主的行为）。时间戳每步 +1。
fn mc_pump(state : @state.AgentState, action : @action.AgentAction) -> @state.AgentState {
  let mut now = 100L
  let mut current = state
  let queue : Array[@action.AgentAction] = [action]
  while not(queue.is_empty()) {
    let head = queue.remove(0)
    now = now + 1
    let (next, cmds) = reduce(current, head, now)
    current = next
    for cmd in flatten_cmds(cmds) {
      match cmd {
        Redispatch(action) => queue.push(action)
        _ => ()
      }
    }
  }
  current
}
