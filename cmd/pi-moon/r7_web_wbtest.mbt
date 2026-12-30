// R7 评审收尾回归：换会话收尾等待的有界性。
//
// R7-m1：旧写法只有外层收尾循环计数（tail_ticks），内层「等队列清空」
// 无界自旋 —— provider 无视 abort 时泵卡在在跑的 effect 里，AbortRequest
// 自己就排在队列中不被归约，/api/new 实测阻塞 45s（注释却写 ~12s）。
// 修后里外两层共用同一份 tick 预算，预算耗尽就继续收尾：reset 入队，
// 迟到的 effect 输出随旧 state 一起被抛下（新 state 由相位/节点守卫挡住，
// 不泄漏进新会话）。

///|
/// 无视 abort 的 effect 表：只在 release 放行后交回答，stop_reason 恒为
/// 「stop」—— provider 无视中断的形状（R7 探针 N6 的可控版）。卡 6s：
/// 要跨过 web_new_session 的 abort 门（500×10ms = 5s）+ tick 预算，
/// 修前内层无界自旋会一直等到 6s 放行。
fn r7_web_ignore_abort_table(
  release : @ref.Ref[Bool],
) -> @runtime.EffectTable {
  {
    run_agent: async fn(_state, dispatch) {
      let mut ticks = 0
      while !release.val && ticks < 3000 {
        @async.sleep(2)
        ticks = ticks + 1
      }
      dispatch.send(@action.LlmStarted)
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [@message.Text("迟到的回答")],
            stop_reason: "stop",
            error_message: None,
            usage: None,
            timestamp: 50L,
          },
          node_id: None,
        }),
      )
    },
    run_tools: async fn(_, _, _) { () },
    run_compact: async fn(_, dispatch) {
      dispatch.send(@action.CompactFailed({ error: "无压缩实现", }))
    },
  }
}

///|
/// R7-m1：provider 无视 abort 时 /api/new 必须在预算内返回（不再等 effect
/// 收尾），新会话文件干净、旧文件的 user 不丢。
async test "R7-m1 无视 abort 时换会话有界返回，不泄漏进新会话" {
  let release = @ref.Ref(false)
  let table = r7_web_ignore_abort_table(release)
  let abort_ref = @ref.Ref(false)
  let (agent, shared, old_paths) = r6_web_setup(
    "_build/webui-test/r7m1-n6",
    table,
    abort_ref,
  )
  let new_paths_ref : @ref.Ref[@session.SessionPaths?] = @ref.Ref(None)
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    // 流式回合开工：effect 无视 abort 地卡住。
    agent.enqueue(@action.UserMessage({ text: "会被抛下的问题", content: [] }))
    @async.sleep(30)
    assert_true(agent.busy())
    // 点「新会话」，tick 预算给 100（≈200ms）—— 修前内层无界自旋要等
    // effect 放行（本探针里 3s）才返回。
    group.spawn_bg(async fn() {
      new_paths_ref.val = Some(
        web_new_session(
          shared,
          agent,
          "_build/webui-test/r7m1-n6",
          "/web/cwd",
          spin_budget=100,
        ),
      )
    })
    let mut ticks = 0
    while new_paths_ref.val is None && ticks < 1600 {
      @async.sleep(5)
      ticks = ticks + 1
    }
    // 关键断言：/api/new 已返回（abort 门 5s + 预算 ~0.2s ≈ 5.2s，远早于
    // effect 的 6s 放行），且无视 abort 的 effect 还在跑 —— 等待有界。
    assert_true(new_paths_ref.val is Some(_))
    assert_true(agent.busy())
    // 放行 effect：迟到的回答随旧 state 被抛下，reset 归约换新会话。
    release.val = true
    let mut settle = 0
    while agent.busy() && settle < 2000 {
      @async.sleep(5)
      settle = settle + 1
    }
    @async.sleep(60)
    stop.val = true
    @async.sleep(5)
    // 新文件：只有 header，迟到回答不泄漏。
    let new_text = web_test_read(new_paths_ref.val.unwrap().file)
    assert_eq(web_test_count_headers(new_text), 1)
    assert_false(new_text.contains("会被抛下的问题"))
    assert_false(new_text.contains("迟到的回答"))
    // 旧文件：user 在（预算耗尽前的 persist 已把它写出去）。
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    assert_true(old_text.contains("会被抛下的问题"))
  })
  @fs.rmdir("_build/webui-test/r7m1-n6", recursive=true) catch { _ => () }
  let _ = abort_ref
}
