// 组合检验：内核决定与宿主行为的一致性。
//
// 场景层（core/loop）验证纯 reducer；穷举层（model_check）验证可达状态空间；
// 这里验证第三层——**注入了真实宿主 effect 表的整环**：宿主各种不自觉
// （漏交结果、发错 id、把用户中断送达晚/早）时，内核的保证依然成立。
// vHarness 语境下这相当于「内核与异步宿主模型的组合证明」的测试替身。

///|
/// 组合观测器：整环跑动的每一步都验一遍不变量 —— 内核决定与宿主行为
/// 交替执行时性质不许被破坏。
fn composition_watch(
  agent : Agent,
  failures : @ref.Ref[Array[String]],
) -> Unit {
  agent.observe(action => {
    let violations = @loop.async_safety_violations(agent.state)
    if not(violations.is_empty()) {
      failures.val.push(action.name() + " 之后：" + violations.join("; "))
    }
  })
}

///|
/// 宿主 effect 表：批次里的第一件事就是把用户中断送达（比宿主补结果更早），
/// 然后照常跑工具、交结果、报批次结束 —— 一个「没有 should_abort 钩子的
/// 自觉宿主」的最坏情况。
fn abort_delivery_table(run_agent_calls : @ref.Ref[Int]) -> EffectTable {
  {
    run_agent: async fn(_state, dispatch) {
      run_agent_calls.val = run_agent_calls.val + 1
      dispatch.send(@action.LlmStarted)
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [
              @message.Text("先查"),
              @message.ToolCallBlock({
                id: "c1",
                name: "read",
                arguments: "{}",
              }),
            ],
            stop_reason: "toolUse",
            error_message: None,
            usage: None,
            timestamp: 0L,
          },
          node_id: None,
        }),
      )
    },
    run_tools: async fn(_state, calls, dispatch) {
      // **宿主补结果之前**，用户中断先进内核（模拟投递时序）。
      dispatch.send(@action.AbortRequest)
      for call in calls {
        dispatch.send(@action.ToolStart(call))
        dispatch.send(
          @action.ToolResult({
            tool_call_id: call.id,
            tool_name: call.name,
            content: [@message.Text("照样跑完了")],
            is_error: false,
            timestamp: 0L,
          }),
        )
      }
      dispatch.send(@action.ToolBatchDone(calls.length()))
    },
    run_compact: async fn(_, _) { () },
  }
}

///|
async test "组合：中断贯穿批次，宿主无钩子 —— 不再起 LLM 调用，结果全配对" {
  let run_agent_calls : @ref.Ref[Int] = @ref.Ref(0)
  let agent = seed_agent(abort_delivery_table(run_agent_calls))
  let failures : @ref.Ref[Array[String]] = @ref.Ref([])
  composition_watch(agent, failures)
  agent.send(@action.UserMessage({ text: "查一下", content: [], }))
  // 中断后的回合必须收工：不再有第二次 LLM 调用（宿主不能再烧钱）。
  assert_eq(run_agent_calls.val, 1)
  assert_eq(agent.state.phase, @common.Idle)
  assert_eq(agent.state.stop_reason, Some(@common.StopReason::Aborted))
  // 每个调用的结果都在（宿主补的也好、内核合成的也好），序列合法。
  assert_eq(failures.val, [])
}

///|
/// 宿主漏交结果：只报 ToolStart / ToolBatchDone，一个 ToolResult 都不给。
/// 内核必须在批次收尾时为孤儿合成失败结果 —— 消息序列不许非法。
fn result_less_table() -> EffectTable {
  {
    run_agent: async fn(_state, dispatch) {
      let last_role = match _state.messages.last() {
        Some(message) => message.role()
        None => ""
      }
      if last_role == "toolResult" {
        dispatch.send(@action.LlmStarted)
        dispatch.send(
          @action.LlmDone({
            message: {
              content: [@message.Text("查完了。")],
              stop_reason: "stop",
              error_message: None,
              usage: None,
              timestamp: 0L,
            },
            node_id: None,
          }),
        )
        return
      }
      dispatch.send(@action.LlmStarted)
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [
              @message.Text("先查"),
              @message.ToolCallBlock({
                id: "c1",
                name: "bash",
                arguments: "{}",
              }),
            ],
            stop_reason: "toolUse",
            error_message: None,
            usage: None,
            timestamp: 0L,
          },
          node_id: None,
        }),
      )
    },
    run_tools: async fn(_state, calls, dispatch) {
      for call in calls {
        dispatch.send(@action.ToolStart(call))
      }
      // 没有结果、直接报批次结束（宿主崩溃的最坏近似）。
      dispatch.send(@action.ToolBatchDone(calls.length()))
    },
    run_compact: async fn(_, _) { () },
  }
}

///|
async test "组合：宿主漏交结果 —— 内核合成失败结果，序列仍然合法" {
  let agent = seed_agent(result_less_table())
  let failures : @ref.Ref[Array[String]] = @ref.Ref([])
  composition_watch(agent, failures)
  agent.send(@action.UserMessage({ text: "查一下", content: [], }))
  // 批次收尾时内核补的失败结果必须出现。
  let mut synthesized = false
  for message in agent.state.messages {
    match message {
      @message.ToolResultMsg(result) =>
        if result.tool_call_id == "c1" &&
          result.is_error &&
          @message.contents_text(result.content).contains("中断") {
          synthesized = true
        }
      _ => ()
    }
  }
  assert_true(synthesized)
  assert_eq(failures.val, [])
  assert_eq(agent.state.phase, @common.Idle)
}

///|
/// 宿主发错 id：报了一个不在批次里的结果。内核必须拒收（宁丢勿错），
/// 批次收尾时再为真调用补孤儿结果。
fn wrong_id_table() -> EffectTable {
  {
    run_agent: async fn(_state, dispatch) {
      let last_role = match _state.messages.last() {
        Some(message) => message.role()
        None => ""
      }
      if last_role == "toolResult" {
        dispatch.send(@action.LlmStarted)
        dispatch.send(
          @action.LlmDone({
            message: {
              content: [@message.Text("查完了。")],
              stop_reason: "stop",
              error_message: None,
              usage: None,
              timestamp: 0L,
            },
            node_id: None,
          }),
        )
        return
      }
      dispatch.send(@action.LlmStarted)
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [
              @message.Text("先查"),
              @message.ToolCallBlock({
                id: "c1",
                name: "read",
                arguments: "{}",
              }),
            ],
            stop_reason: "toolUse",
            error_message: None,
            usage: None,
            timestamp: 0L,
          },
          node_id: None,
        }),
      )
    },
    run_tools: async fn(_state, calls, dispatch) {
      for call in calls {
        dispatch.send(@action.ToolStart(call))
      }
      dispatch.send(
        @action.ToolResult({
          tool_call_id: "zz",
          tool_name: "read",
          content: [@message.Text("发错的 结果")],
          is_error: false,
          timestamp: 0L,
        }),
      )
      dispatch.send(@action.ToolBatchDone(calls.length()))
    },
    run_compact: async fn(_, _) { () },
  }
}

///|
async test "组合：宿主发错 id —— 无主结果被拒收，真调用由内核补孤儿结果" {
  let agent = seed_agent(wrong_id_table())
  let failures : @ref.Ref[Array[String]] = @ref.Ref([])
  composition_watch(agent, failures)
  agent.send(@action.UserMessage({ text: "查一下", content: [], }))
  // zz 的结果不许进 messages。
  for message in agent.state.messages {
    match message {
      @message.ToolResultMsg(result) =>
        assert_false(result.tool_call_id == "zz")
      _ => ()
    }
  }
  // c1 的结果必须有（内核合成的失败结果）。
  let mut c1_resolved = false
  for message in agent.state.messages {
    match message {
      @message.ToolResultMsg(result) =>
        if result.tool_call_id == "c1" {
          c1_resolved = true
        }
      _ => ()
    }
  }
  assert_true(c1_resolved)
  assert_eq(failures.val, [])
}

///|
/// 组合 + 队列：中断后的回合收工时，队列里的 followUp 不被自动投递
/// （取消不能放出排在后面的动作）—— 整环版本。
async test "组合：中断后队列不自动投递" {
  let agent = seed_agent(abort_delivery_table(@ref.Ref(0)))
  let failures : @ref.Ref[Array[String]] = @ref.Ref([])
  composition_watch(agent, failures)
  // 扩展注入点模拟：turn_start 送达时（effect 边界）把 followUp 排进队列
  // —— 与扩展包在回合开始时插话的真实路径同一条。
  let sink_agent : @ref.Ref[Agent?] = @ref.Ref(None)
  agent.deliver_actions({
    deliver: async fn(action) {
      match action {
        @action.TurnStart =>
          match sink_agent.val {
            Some(agent) =>
              agent.enqueue(
                @action.QueueInput({
                  text: "答完接着说",
                  content: [],
                  kind: @common.FollowUp,
                }),
              )
            None => ()
          }
        _ => ()
      }
    },
  })
  sink_agent.val = Some(agent)
  agent.send(@action.UserMessage({ text: "查一下", content: [], }))
  // 中断收工：followUp 留在队列里，不自动开新回合。
  assert_eq(agent.state.phase, @common.Idle)
  assert_eq(agent.state.stop_reason, Some(@common.StopReason::Aborted))
  assert_eq(agent.state.follow_up_queue.length(), 1)
  assert_eq(failures.val, [])
}
