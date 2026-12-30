// R6-M1 / R6-M2 回归：Web UI 换会话与 steer 的并发形状。
//
// R6-M1（abort 门失效）：旧门 `if agent.pending()` 在 effect 在跑期间恒为
// false（flush_deferred 先 remove(0) 再 await）—— 流式中点新会话不发
// AbortRequest，回答归约到旧 state 后被 reset 抹掉、落盘器又跳过，旧文件
// 永远缺回答；init_file 的 async IO 让「flush 成功 → enqueue(reset)」之间
// 有 await，窗口里的 user 两个文件都不在。
// R6-M2（steer 语义回退）：cba9e08 把 /api/send 改 enqueue 后，回合在跑时
// QueueInput 要等回合结束才归约，steer 退化成回合后的普通新回合。

///|
/// 可控 effect 表：run_agent 轮询 abort（复刻 provider 的 should_abort），
/// 被掐或放行后交回一条回答；`blocks` 控制前几次调用阻塞。
fn r6_web_blocking_table(
  abort_ref : @ref.Ref[Bool],
  release : @ref.Ref[Bool],
  saw_abort : @ref.Ref[Bool],
  blocks : @ref.Ref[Int],
) -> @runtime.EffectTable {
  {
    run_agent: async fn(_state, dispatch) {
      if blocks.val > 0 {
        blocks.val = blocks.val - 1
        let mut ticks = 0
        while !abort_ref.val && !release.val && ticks < 1500 {
          @async.sleep(2)
          ticks = ticks + 1
        }
        saw_abort.val = abort_ref.val
      }
      dispatch.send(@action.LlmStarted)
      dispatch.send(
        @action.LlmDone({
          message: {
            content: [@message.Text("可控回答")],
            stop_reason: (if abort_ref.val { "aborted" } else { "stop" }),
            error_message: None,
            usage: Some({
              input_tokens: 10,
              output_tokens: 5,
              total_tokens: 15,
              cost_total: 0.01,
            }),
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
/// 与 run_webui 同形的测试底座：初始 state + agent + shared（abort 用外部
/// 传入的 Ref，provider 闭包读到的是同一个）+ observer + 泵 + 落盘器。
async fn r6_web_setup(
  agent_dir : String,
  table : @runtime.EffectTable,
  abort_ref : @ref.Ref[Bool],
) -> (@runtime.Agent, WebShared, @session.SessionPaths) {
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  let paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let (state, _) = @loop.reduce(
    web_test_state(paths.id, paths.file),
    @action.PromptInit({ system_prompt: "你是助手", tools: [] }),
    1L,
  )
  let (state, _) = @loop.reduce(state, @action.ModelInit(web_test_model()), 2L)
  let agent = @runtime.Agent::new(state, table, fn() { 100L })
  let (writer, _) = @session.SessionWriter::new(paths.file, paths.id).flush(agent.state) catch {
    err => abort(err.to_string())
  }
  let shared : WebShared = {
    abort: abort_ref,
    switching: @ref.Ref(false),
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
    dirty_gen: @ref.Ref(0),
    writer: @ref.Ref(Some(writer)),
    pending: @ref.Ref(None),
    persist_lock: @async.Mutex(),
  }
  web_install_observer(agent, shared)
  (agent, shared, paths)
}

///|
/// 与 run_webui 同形的泵 + 落盘器（R6-M1 之后的形状：落盘器不再跳过换会话
/// 窗口 —— 旧 writer + 旧 state 恰好把窗口里迟到的尾巴补进旧文件）。
fn r6_web_spawn_loops(
  group : @async.TaskGroup[Unit],
  agent : @runtime.Agent,
  shared : WebShared,
  stop : @ref.Ref[Bool],
) -> Unit {
  group.spawn_bg(async fn() {
    while !stop.val {
      if agent.pending() {
        agent.run()
      } else {
        @async.sleep(3)
      }
    }
  })
  group.spawn_bg(async fn() {
    while !stop.val {
      @async.sleep(20)
      if shared.dirty.val {
        shared.persist_lock.acquire()
        let gen0 = shared.dirty_gen.val
        web_persist_locked(shared, agent)
        shared.persist_lock.release()
        if shared.dirty_gen.val == gen0 {
          shared.dirty.val = false
        }
      }
    }
  })
}

///|
/// W1（R6-M1 主形状）：LLM effect 在跑（pending() 恒 false）时点新会话 ——
/// 必须发 AbortRequest（effect 被掐停），回答必须落进旧文件，新文件干净。
async test "R6-M1 W1：effect 在跑时点新会话，abort 发出、回答进旧文件" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(1)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, old_paths) = r6_web_setup("_build/webui-test/r6m1-w1", table, abort_ref)
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    // 流式回合开工：user 已归约、effect 阻塞中 —— 此刻 pending() 恒 false。
    agent.enqueue(@action.UserMessage({ text: "在跑回合的问题", content: [] }))
    @async.sleep(30)
    assert_true(agent.busy())
    assert_false(agent.pending())
    // 点「新会话」。
    let new_paths = web_new_session(shared, agent, "_build/webui-test/r6m1-w1", "/web/cwd")
    assert_true(saw_abort.val)
    @async.sleep(40)
    stop.val = true
    @async.sleep(5)
    // 旧文件：user 与回答都在（修前：user 在、回答被 reset 抹掉且没落盘）。
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    assert_true(old_text.contains("在跑回合的问题"))
    assert_true(old_text.contains("可控回答"))
    // 新文件：只有 header，无旧对话泄漏。
    let new_text = web_test_read(new_paths.file)
    assert_eq(web_test_count_headers(new_text), 1)
    assert_false(new_text.contains("在跑回合"))
    let _ = shared
  })
  @fs.rmdir("_build/webui-test/r6m1-w1", recursive=true) catch { _ => () }
}

///|
/// W3（R6-M1）：send 后立刻点新会话（user 还在队列里）—— 换会话窗口里
/// observer 不得清中断标志，否则泵先归约 user、在跑的 effect 读不到 abort，
/// 回合跑到尾才停。
async test "R6-M1 W3：窗口里的 user 不清中断标志，effect 立即被掐" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(1)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, old_paths) = r6_web_setup("_build/webui-test/r6m1-w3", table, abort_ref)
  let new_paths_ref : @ref.Ref[@session.SessionPaths?] = @ref.Ref(None)
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    // web_new_session 先跑（泵还没起）：过 abort 门、入队 AbortRequest、
    // 进有界等待 —— 等待要靠泵归约才能退出。
    group.spawn_bg(async fn() {
      new_paths_ref.val = Some(
        web_new_session(shared, agent, "_build/webui-test/r6m1-w3", "/web/cwd"),
      )
    })
    // user 先入队（泵还没起，没人归约它），web_new_session 随后入场：
    // 它过 abort 门时 queue = [user]，AbortRequest 入队后 queue = [user, AbortRequest]。
    agent.enqueue(@action.UserMessage({ text: "排队中的问题", content: [] }))
    // 等 web_new_session 进入场（switching 置真）再起泵。
    let mut gate_ticks = 0
    while !shared.switching.val && gate_ticks < 200 {
      @async.sleep(5)
      gate_ticks = gate_ticks + 1
    }
    assert_true(shared.switching.val)
    r6_web_spawn_loops(group, agent, shared, stop)
    // 等 web_new_session 收尾。
    let mut ticks = 0
    while new_paths_ref.val is None && ticks < 1000 {
      @async.sleep(5)
      ticks = ticks + 1
    }
    assert_true(new_paths_ref.val is Some(_))
    assert_true(saw_abort.val)
    @async.sleep(30)
    stop.val = true
    @async.sleep(5)
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    // 窗口里入队的 user 不丢：进旧文件（reset 入队前到达的都归旧会话）。
    assert_true(old_text.contains("排队中的问题"))
    let new_text = web_test_read(new_paths_ref.val.unwrap().file)
    assert_eq(web_test_count_headers(new_text), 1)
    assert_false(new_text.contains("排队中的问题"))
    let _ = release
  })
  @fs.rmdir("_build/webui-test/r6m1-w3", recursive=true) catch { _ => () }
  let _ = abort_ref
}

///|
/// W4（R6-M1）：换会话过程中零散到达的 user，每条都必须落在**某一个**文件
/// 里（修前 init_file 的 await 窗口让 26/30 两个文件都没有）。
async test "R6-M1 W4：换会话窗口零散到达的 user 全部落盘" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(0)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, old_paths) = r6_web_setup("_build/webui-test/r6m1-w4", table, abort_ref)
  let new_paths_ref : @ref.Ref[@session.SessionPaths?] = @ref.Ref(None)
  let stop = @ref.Ref(false)
  let texts = ["窗口消息一", "窗口消息二", "窗口消息三", "窗口消息四"]
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    group.spawn_bg(async fn() {
      new_paths_ref.val = Some(
        web_new_session(shared, agent, "_build/webui-test/r6m1-w4", "/web/cwd"),
      )
    })
    // 窗口期零散注入（覆盖 init_file / 等待 / 尾 flush / reset 入队各阶段）。
    for index in 0..<texts.length() {
      agent.enqueue(@action.UserMessage({ text: texts[index], content: [] }))
      @async.sleep(4)
    }
    let mut ticks = 0
    while new_paths_ref.val is None && ticks < 1000 {
      @async.sleep(5)
      ticks = ticks + 1
    }
    assert_true(new_paths_ref.val is Some(_))
    @async.sleep(60)
    stop.val = true
    @async.sleep(5)
    let old_text = web_test_read(old_paths.file)
    let new_text = web_test_read(new_paths_ref.val.unwrap().file)
    // 每条消息恰好落进一个文件（旧 xor 新），两边都没有即丢。
    for index in 0..<texts.length() {
      let in_old = old_text.contains(texts[index])
      let in_new = new_text.contains(texts[index])
      assert_true(in_old || in_new)
      assert_false(in_old && in_new)
    }
    let _ = saw_abort
  })
  @fs.rmdir("_build/webui-test/r6m1-w4", recursive=true) catch { _ => () }
  let _ = abort_ref
  let _ = release
}

///|
/// W2（R6-M2）：流式中 steer —— web_queue_input 同步归约进 steer_queue，
/// turn.end 在**本回合内**续投（第二回合），不是回合后的普通新回合。
async test "R6-M2 W2：流式中 steer 回合内投递" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(1)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, _paths) = r6_web_setup("_build/webui-test/r6m2-w2", table, abort_ref)
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    agent.enqueue(@action.UserMessage({ text: "第一问", content: [] }))
    @async.sleep(30)
    assert_true(agent.busy())
    // /api/send 的 steer（回合在跑分支）：同步归约。
    web_queue_input(agent, "steer 插进来的话", Some(@common.Steer))
    assert_eq(agent.state.steer_queue.length(), 1)
    // UI 的「已排队（steer）」事件此刻就发出（修前 enqueue 要等回合结束才归约）。
    let mut queue_event = false
    for event in shared.events.val {
      if event.contains("\"t\":\"queue\"") && event.contains("steer") {
        queue_event = true
      }
    }
    assert_true(queue_event)
    // 放行 → turn.end → steer 回合内续投 → 第二回合跑完。
    release.val = true
    let mut ticks = 0
    while agent.state.turn_index < 2 && ticks < 1000 {
      @async.sleep(5)
      ticks = ticks + 1
    }
    assert_eq(agent.state.turn_index, 2)
    // steer 的话以 user 消息进了内存。
    let mut found = false
    for m in agent.state.messages {
      if @message.contents_text(m.content()) == "steer 插进来的话" {
        found = true
      }
    }
    assert_true(found)
    assert_true(agent.state.phase == @common.Idle)
    stop.val = true
    @async.sleep(5)
    let _ = saw_abort
  })
  @fs.rmdir("_build/webui-test/r6m2-w2", recursive=true) catch { _ => () }
  let _ = abort_ref
  let _ = release
}

///|
/// W2 对照：空闲时 steer 请求走泵队列（enqueue），不进 steer_queue ——
/// 空闲时它本来就是「接着说」的正常输入。
async test "R6-M2 空闲时 steer 请求走泵队列" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(0)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, _paths) = r6_web_setup("_build/webui-test/r6m2-idle", table, abort_ref)
  web_queue_input(agent, "空闲时的话", Some(@common.Steer))
  assert_true(agent.pending())
  assert_eq(agent.state.steer_queue.length(), 0)
  let _ = shared
  @fs.rmdir("_build/webui-test/r6m2-idle", recursive=true) catch { _ => () }
}
