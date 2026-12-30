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
  let wrote = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      written.push(line)
      if !halved.val {
        halved.val = true
        // 写循环进行中：泵 push 1700 条 → 到 1601 条时触发砍半（drop=801，
        // base 0→801，数组换成 late-796..late-1595 的窗口，后续追加进新
        // 数组）。
        for index in 0..<1700 {
          web_push(shared, "late-" + index.to_string())
        }
      }
    },
    fn() {
      "{\"t\":\"snapshot\"}"
    },
  )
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
  let wrote2 = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      resumed.push(line)
    },
    fn() {
      "{\"t\":\"snapshot\"}"
    },
  )
  assert_true(wrote2)
  assert_true(resumed.length() > 0)
  assert_true(resumed[0].contains("late-1596"))
  assert_true(resumed[resumed.length() - 1].contains("late-1699"))
  // 帧末 cursor = 801 + 904 = 1705（下一条新事件的绝对序号）。
  assert_eq(cursor.val, 1705)
}

///|
/// R7-m5 的 effect 表：run_agent 正常收尾；run_compact 轮询 abort（复刻
/// 修后 run_compact_effect 的 should_abort 语义），查到就 CompactFailed，
/// 6s 内没查到才 CompactDone —— 无视中断的压缩会拖满 6s。
fn r7_web_compact_table(
  abort_ref : @ref.Ref[Bool],
  saw_abort : @ref.Ref[Bool],
) -> @runtime.EffectTable {
  {
    run_agent: async fn(_state, dispatch) {
      // 回答要够长（~1 万字符 ≈ 2600 估算 token > keep_recent 500）：
      // 两回合的长回答让 plan_cut 的切点落在回合 2 中间，摘要才有
      // 东西可摘（单回合长回答会切进 history_end=0 的死区 → 没什么可压）。
      let mut long = ""
      for _ in 0..<400 {
        long = long + "这是一段足够长的回答内容，用来把估算顶过保留阈值。"
      }
      dispatch.send(@action.LlmStarted)
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [@message.Text(long)],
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
    run_compact: async fn(_state, dispatch) {
      let mut ticks = 0
      while !abort_ref.val && ticks < 3000 {
        @async.sleep(2)
        ticks = ticks + 1
      }
      saw_abort.val = abort_ref.val
      if abort_ref.val {
        dispatch.send(
          @action.CompactFailed({ error: "压缩中止：用户中断（对话原样保留）", }),
        )
      } else {
        dispatch.send(
          @action.CompactDone({
            messages: _state.messages,
            summary: "摘要",
            tokens_before: 10,
            summarized_count: 0,
            kept_count: _state.messages.length(),
            usage: None,
          }),
        )
      }
    },
  }
}

///|
/// R7-m5：自动压缩期间点「新会话」不再阻塞到压缩结束 —— abort 门发出的
/// 中断让 run_compact 在行边界放弃（CompactFailed，历史原样保留），
/// /api/new 在秒级内返回。
async test "R7-m5 压缩中点新会话：压缩被中止、换会话快速完成" {
  let abort_ref = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let table = r7_web_compact_table(abort_ref, saw_abort)
  let (agent, shared, old_paths) = r6_web_setup(
    "_build/webui-test/r7m5-s4",
    table,
    abort_ref,
  )
  let new_paths_ref : @ref.Ref[@session.SessionPaths?] = @ref.Ref(None)
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    // 先落一回合历史：旧文件有 user + 回答。
    agent.enqueue(@action.UserMessage({ text: "第一问", content: [] }))
    let mut settle = 0
    while (agent.pending() || agent.busy()) && settle < 1000 {
      @async.sleep(5)
      settle = settle + 1
    }
    // 第二回合（两个回合的长回答让 plan_cut 的切点落在回合 2 中间：
    // 摘要吃掉回合 1，切不进「回合 0 之前」的死区）。
    agent.enqueue(@action.UserMessage({ text: "第二问", content: [] }))
    let mut settle2 = 0
    while (agent.pending() || agent.busy()) && settle2 < 1000 {
      @async.sleep(5)
      settle2 = settle2 + 1
    }
    // 等落盘器把回合写进旧文件（400ms/20ms 轮询节奏）。
    let mut flushed = 0
    while !old_file_has(old_paths.file, "第一问") && flushed < 400 {
      @async.sleep(10)
      flushed = flushed + 1
    }
    assert_true(old_file_has(old_paths.file, "第一问"))
    // 发起压缩（与 /api/compact 及自动压缩同一入口形状）。
    agent.enqueue(@action.CompactRequest(@compact.Manual))
    @async.sleep(20)
    assert_true(agent.state.compacting)
    assert_true(agent.busy())
    // 压缩在跑时点「新会话」。修后：abort 门置位 → run_compact 在轮询点
    // 放弃 → 秒级返回。修前：/api/new 要等压缩 6s 跑完。
    group.spawn_bg(async fn() {
      new_paths_ref.val = Some(
        web_new_session(shared, agent, "_build/webui-test/r7m5-s4", "/web/cwd"),
      )
    })
    let mut ticks = 0
    while new_paths_ref.val is None && ticks < 400 {
      @async.sleep(5)
      ticks = ticks + 1
    }
    // 2s 内返回（远小于压缩的 6s 时限），且压缩确实是被中断收掉的。
    assert_true(new_paths_ref.val is Some(_))
    assert_true(saw_abort.val)
    assert_false(agent.state.compacting)
    @async.sleep(60)
    stop.val = true
    @async.sleep(5)
    // 旧文件：历史与「压缩中止」的 error 记录都在（CompactFailed 不动
    // messages）。
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    assert_true(old_text.contains("第一问"))
    assert_true(old_text.contains("第二问"))
    assert_true(old_text.contains("压缩中止"))
    // 新文件：只有 header，无旧对话泄漏。
    let new_text = web_test_read(new_paths_ref.val.unwrap().file)
    assert_eq(web_test_count_headers(new_text), 1)
    assert_false(new_text.contains("第一问"))
  })
  @fs.rmdir("_build/webui-test/r7m5-s4", recursive=true) catch { _ => () }
}

///|
async fn old_file_has(path : String, needle : String) -> Bool {
  web_test_read(path).contains(needle)
}

///|
/// obs-3：cursor 落进被砍区间时不再静默跳 —— 先发全量 snapshot 让页面
/// 整体重渲染（丢的若是 turn end / reset，页面会停在「生成中」或滞留
/// 旧会话），然后跳过整个积压，只续传未来的事件；重放积压会重复渲染。
async test "obs-3 砍半丢事件时发 snapshot resync，不再无感知" {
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
  // 制造真实砍半：1700 条 → 到 1601 条时 drop=801，base=801；砍掉
  // evt-0..evt-800，窗口剩 evt-801..evt-1600（800 条），setup 里继续追加
  // 的 evt-1601..evt-1699（99 条）进新窗口 —— 共 899 条。
  for index in 0..<1700 {
    web_push(shared, "evt-" + index.to_string())
  }
  // 连接停在 abs 1（evt-1 之后的都没见过，而 0..800 已被砍掉）。
  let cursor : @ref.Ref[Int] = @ref.Ref(1)
  let written : Array[String] = []
  let snapshot_calls : @ref.Ref[Int] = @ref.Ref(0)
  let wrote = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      written.push(line)
    },
    fn() {
      snapshot_calls.val = snapshot_calls.val + 1
      "{\"t\":\"snapshot\",\"phase\":\"idle\"}"
    },
  )
  // resync：写了 snapshot，cursor 跳到「当前队尾」，本帧不重放积压。
  assert_true(wrote)
  assert_eq(snapshot_calls.val, 1)
  assert_eq(written.length(), 1)
  assert_true(written[0].contains("\"t\":\"snapshot\""))
  // cursor = base(801) + 窗口长度(899) = 1700 = 下一条新事件的绝对序号。
  assert_eq(cursor.val, 1700)
  // 下一帧起只收新事件：push 一条新的，正常续传。
  web_push(shared, "fresh-1")
  let after : Array[String] = []
  let wrote2 = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      after.push(line)
    },
    fn() {
      "{\"t\":\"snapshot\"}"
    },
  )
  assert_true(wrote2)
  assert_eq(after.length(), 1)
  assert_true(after[0].contains("fresh-1"))
  assert_eq(cursor.val, 1701)
}
