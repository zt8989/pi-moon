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

///|
/// R7-m4：写循环期间队列砍半，cursor 回写不得过推进。
///
/// emit 首次调用（= 写循环进行中）往共享队列 push 1700 条：前 1596 条
/// 原地追加进同一个数组对象（写循环边界随之变长，这些事件照样送达 ——
/// 是「少丢不错」的良性变异），数组到 1601 条时触发砍半（drop=801，
/// base 0→801，shared.events.val 换成新数组，被捕获的旧数组冻结在
/// 1601 条）。修前回写现读 shared.base.val：cursor = 新 base 801 + 冻结
/// 长度 1601 = 2402，比正确值（最后已写事件绝对序号 1600 + 1 = 1601）
/// 大 801 —— 该连接随后漏掉整个新数组窗口。修后用与 events 同步段
/// 抓下的 base(0) 回写：cursor = 0 + 1601 = 1601。
async test "R7-m4 写循环中砍半：cursor 回写用快照 base，不过推进" {
  let shared : WebShared = {
    abort: @ref.Ref(false),
    switching: @ref.Ref(false),
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
    dirty_gen: @ref.Ref(0),
    writer: @ref.Ref(None),
    pending: @ref.Ref(None),
    persist_lock: @async.Mutex(),
  }
  // 窗口里先放 5 条（绝对序号 0..4）；连接已消费到 3（0..2 已收）。
  for index in 0..<5 {
    web_push(shared, "evt-" + index.to_string())
  }
  let cursor : @ref.Ref[Int] = @ref.Ref(3)
  let written : Array[String] = []
  let halved = @ref.Ref(false)
  let wrote = web_sse_tick(shared, cursor, async fn(line) {
    written.push(line)
    if !halved.val {
      halved.val = true
      // 写循环进行中：泵 push 1700 条 → >1600 触发砍半（drop=905，
      // base 0→905，数组换成 late-900..late-1699 的 800 条窗口）。
      for index in 0..<1700 {
        web_push(shared, "late-" + index.to_string())
      }
    }
  })
  // e3、e4 写出后数组被追加到 1601 条，写循环把追加进旧数组的
  // late-0..late-1595 一并送达（良性：少丢不错）；cursor = 快照 base(0)
  // + 冻结长度(1601) = 1601。
  assert_true(wrote)
  assert_eq(written.length(), 1598)
  assert_true(written[0].contains("evt-3"))
  assert_true(written[1].contains("evt-4"))
  assert_true(written[2].contains("late-0"))
  assert_true(written[written.length() - 1].contains("late-1595"))
  assert_eq(cursor.val, 1601)
  // 下一帧：start = 1601 - 801 = 800，从新数组窗口的绝对序号 1601
  // （late-1596）续传到队尾 late-1699；修前 cursor=2402 会算出
  // start=1601 ≥ 904 → 整帧空转，这 104 条全部漏掉。
  let resumed : Array[String] = []
  let wrote2 = web_sse_tick(shared, cursor, async fn(line) {
    resumed.push(line)
  })
  assert_true(wrote2)
  assert_true(resumed.length() > 0)
  assert_true(resumed[0].contains("late-1596"))
  assert_true(resumed[resumed.length() - 1].contains("late-1699"))
  // 帧末 cursor = 801 + 904 = 1705（下一条新事件的绝对序号）。
  assert_eq(cursor.val, 1705)
}
