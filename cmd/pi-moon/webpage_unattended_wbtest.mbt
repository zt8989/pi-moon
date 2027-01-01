// per-turn 自主收尾（unattended）的桥侧接线 —— 与 webpage_wbtest（native-only）
// 共用 helper。三块：置真 / 粘住（T24）、observer 重估（T25）、工厂同源（T26）。

///|
/// 一个最小条目：真工厂 + observer 已挂（不落盘）。
async fn unattended_test_entry(
  shared : WebShared,
  group : @async.TaskGroup[Unit],
) -> KernelSession {
  web_test_zero(shared, None, group)
  web_entry_for(shared, Some("page-unattended")).unwrap()
}

///|
async test "T24：web_reader_release 摘掉最后一个读者且 running → 置真；再挂读者不清（粘住）" {
  @async.with_task_group(group => {
    let shared = web_test_shared(None, group)
    let entry = unattended_test_entry(shared, group)
    assert_eq(entry.unattended.val, false)
    // 没在跑的回合：摘读者不置真（「回合在跑」才算没人看得起作用）。
    let idle_reader = web_reader_add(entry, @ref.Ref(0))
    web_reader_release(entry, idle_reader)
    assert_eq(entry.unattended.val, false)
    // running 期间摘掉最后一个读者 → 置真。
    entry.running.val = true
    let r1 = web_reader_add(entry, @ref.Ref(0))
    let r2 = web_reader_add(entry, @ref.Ref(0))
    web_reader_release(entry, r1)
    assert_eq(entry.unattended.val, false)
    web_reader_release(entry, r2)
    assert_eq(entry.unattended.val, true)
    // 粘住：中途再挂读者不清（那是排队请求的读者）。
    let _late = web_reader_add(entry, @ref.Ref(0))
    assert_eq(entry.unattended.val, true)
    entry.running.val = false
    ()
  })
}

///|
/// run_agent 为空转的工厂：UserMessage 归约后开回合但不产生 TurnEnd，
/// 便于逐条泵 action 观察 observer 的重估臂（回合驱动语义由 T24 / 生产代码
/// 覆盖，这里只测 observer 本身）。
fn unattended_noop_factory() -> WebAgentFactory {
  {
    create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
      let _ = restore
      let _ = abort
      let _ = unattended
      let _ = session_path
      let agent = @runtime.Agent::new(
        @state.create_initial_state(
          @state.InitialStateOptions::defaults(session_id, "web-test-cwd"),
        ),
        {
          run_agent: async fn(_state, _dispatch) { () },
          run_tools: async fn(_state, _calls, _dispatch) { () },
          run_compact: async fn(_state, _dispatch) { () },
        },
        fn() { 0L },
      )
      seed(agent, "你是助手", [], web_test_model_spec())
      agent
    },
  }
}

///|
async test "T25：observer 在 UserMessage / QueueDelivered(FollowUp) 重估，TurnEnd 清零" {
  @async.with_task_group(group => {
    let shared : WebShared = {
      ..web_test_shared(None, group),
      factory: unattended_noop_factory(),
    }
    let entry = unattended_test_entry(shared, group)
    assert_eq(entry.unattended.val, false)
    // UserMessage 且 readers 空 → true（开工按当时读者重估）。
    entry.agent.enqueue(@action.UserMessage({ text: "你好", content: [] }))
    entry.agent.run()
    assert_eq(entry.unattended.val, true)
    // UserMessage 且 readers 非空 → false。
    let reader = web_reader_add(entry, @ref.Ref(0))
    entry.agent.enqueue(@action.UserMessage({ text: "再来", content: [] }))
    entry.agent.run()
    assert_eq(entry.unattended.val, false)
    // QueueDelivered(FollowUp) 且 readers 空 → true（FollowUp 开工只发
    // QueueDelivered，不发 UserMessage）；Steer → 不重估。
    web_reader_release(entry, reader)
    entry.agent.enqueue(
      @action.QueueDelivered({ text: "排队", content: [], kind: @common.FollowUp }),
    )
    entry.agent.run()
    assert_eq(entry.unattended.val, true)
    entry.agent.enqueue(
      @action.QueueDelivered({ text: "插队", content: [], kind: @common.Steer }),
    )
    entry.agent.run()
    assert_eq(entry.unattended.val, true)
    // TurnEnd → 清零。
    entry.agent.enqueue(@action.TurnEnd)
    entry.agent.run()
    assert_eq(entry.unattended.val, false)
    ()
  })
}

///|
/// T26：工厂闭包读条目 Ref（同 abort 的 F1 口径）—— 工厂把收到的 unattended
/// Ref 置真，条目上的标志跟着变才是同一个 Ref。
async test "T26：工厂收到的 unattended Ref 与条目上是同一个" {
  @async.with_task_group(group => {
    let marker : WebAgentFactory = {
      create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
        let _ = abort
        let _ = session_path
        unattended.val = true
        (web_test_factory(5).create)(session_id, restore, abort, unattended, session_path)
      },
    }
    let shared : WebShared = { ..web_test_shared(None, group), factory: marker, }
    let entry = unattended_test_entry(shared, group)
    assert_eq(entry.unattended.val, true)
    ()
  })
}
