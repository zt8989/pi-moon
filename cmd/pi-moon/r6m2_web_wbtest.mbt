// R6-m2 自动压缩检查点的集成回归：旧 Web UI 的 web_pump_tick 随页面退役，
// 检查点搬进多会话架构的回合驱动任务（webpage_session.mbt 的 web_turn_spawn
// —— run() 返回 = 环完全停下来，唯一安全的压缩发起点）。本文件验证新位置
// 的三档行为：超阈值发起、低于阈值不发起、开关关闭不发起。
//
// 「发起了」的凭证与旧测试同一颗：noop 表没有压缩实现，CompactRequest 走完整
// 一轮后（有切点回 CompactFailed，没切点回 CompactDone(0 条)）把 last_compaction
// 置位。running 复位在驱动任务体最后，晚于压缩检查点 —— while running 等到的
// 一定是压缩判完之后的状态。

///|
/// usage.total 可调的测试工厂：run_agent 一段就完，最后一条 assistant 带
/// 指定的累计用量（超不超阈值由它决定）。
fn web_compact_factory(usage_total : Int32) -> WebAgentFactory {
  {
    create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
      let _ = session_path
      let _ = abort
      let _ = unattended
      let table : @runtime.EffectTable = {
        run_agent: async fn(state, dispatch) {
          dispatch.send(@action.LlmStarted)
          dispatch.send(
            @action.LlmDone({
              message: {
                content: [@message.Text("[" + state.session_id + "] 完成")],
                stop_reason: "stop",
                error_message: None,
                usage: Some({
                  input_tokens: usage_total - 50,
                  cache_read_tokens: 0,
                  cache_creation_tokens: 0,
                  output_tokens: 50,
                  reasoning_tokens: 0,
                  total_tokens: usage_total,
                  cost_total: 0.01,
                }),
                timestamp: 0L,
              },
              node_id: None,
            }),
          )
        },
        run_tools: async fn(_, _, _) { () },
        run_compact: async fn(_, _) { () },
      }
      let agent = @runtime.Agent::new(
        @state.create_initial_state(
          @state.InitialStateOptions::defaults(session_id, "web-test-cwd"),
        ),
        table,
        fn() { 0L },
      )
      match restore {
        Some(data) => agent.send(@action.SessionRestored(data))
        None => seed(agent, "你是助手", [], web_test_model_spec())
      }
      agent
    },
  }
}

///|
/// 驱动一个回合跑到 running 复位（含压缩检查点）。
async fn web_compact_round(
  shared : WebShared,
  group : @async.TaskGroup[Unit],
) -> @runtime.Agent {
  web_test_zero(shared, None, group)
  let entry = web_entry_for(shared, Some("page-r6m2")).unwrap()
  let _ = web_dispatch(shared, entry, "问题")
  while entry.running.val {
    @async.sleep(20)
  }
  entry.agent
}

///|
async test "R6-m2 集成：web_turn_spawn 回合停下后触发自动压缩（超阈值）" {
  // web_test_model_spec 的 context_window = 1000（reserve 钳到 200 → 阈值 800）；
  // usage total 900 超阈值 → 必须发起压缩。
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(None, group),
      factory: web_compact_factory(900),
      compaction_enabled: true,
    }
    let agent = web_compact_round(shared, group)
    assert_true(agent.state.last_compaction is Some(_))
    assert_false(agent.state.compacting)
  })
}

///|
async test "R6-m2 集成：低于阈值不发起（对照）" {
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(None, group),
      factory: web_compact_factory(15),
      compaction_enabled: true,
    }
    let agent = web_compact_round(shared, group)
    assert_true(agent.state.last_compaction is None)
  })
}

///|
async test "R6-m2 集成：enabled=false 超阈值也不自动压（手动 /compact 不受影响）" {
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(None, group),
      factory: web_compact_factory(900),
      compaction_enabled: false,
    }
    let agent = web_compact_round(shared, group)
    assert_true(agent.state.last_compaction is None)
  })
}
