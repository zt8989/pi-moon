// Web UI「＋ 新会话」的服务端半边 —— 真实 agent + 真实文件 IO（native）。
//
// 验证的铁律（R4 M-1 / m-1）：
// 1. 文件身份 = 会话身份：响应 id == 文件名 id == header id == state.session_id，
//    按响应 id 能 `find_file_by_id` 找回文件；
// 2. writer 的换新只在 ConversationReset 归约之后：换会话窗口期落盘器不 flush，
//    新文件里**只有**新会话（旧对话一行都不泄漏）。

///|
fn web_test_state(session_id : String, session_path : String) -> @state.AgentState {
  @state.create_initial_state({
    system_prompt: "你是助手",
    provider_name: "demo",
    model_id: "demo-1",
    thinking_level: "high",
    tool_names: [],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id,
    cwd: "/web/cwd",
    session_path,
    trace: None,
  })
}

///|
fn web_test_model() -> @action.ModelSpec {
  {
    provider: "demo",
    model_id: "demo-1",
    thinking_level: "high",
    reasoning: true,
    capabilities: {
      mid_convo_system_messages: false,
      mid_convo_tool_additions: false,
      developer_role: true,
    },
    context_window: 1000,
  }
}

///|
async fn web_test_agent(
  session_id : String,
  session_path : String,
) -> @runtime.Agent {
  let (state, _) = @loop.reduce(
    web_test_state(session_id, session_path),
    @action.PromptInit({ system_prompt: "你是助手", tools: [] }),
    1L,
  )
  let (state, _) = @loop.reduce(state, @action.ModelInit(web_test_model()), 2L)
  let (state, _) = @loop.reduce(
    state,
    @action.UserMessage({ text: "旧会话的问题", content: [] }),
    3L,
  )
  let (state, _) = @loop.reduce(state, @action.LlmStarted, 4L)
  let (state, _) = @loop.reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("旧会话的回答")],
        stop_reason: "stop",
        error_message: None,
        usage: Some({
          input_tokens: 10,
          output_tokens: 5,
          total_tokens: 15,
          cost_total: 0.01,
        }),
        timestamp: 5L,
      },
      node_id: None,
    }),
    5L,
  )
  let (state, _) = @loop.reduce(state, @action.TurnEnd, 6L)
  @runtime.Agent::new(state, @runtime.noop_effect_table(), fn() { 7L })
}

///|
fn web_test_shared(
  writer : @session.SessionWriter?,
) -> WebShared {
  {
    abort: @ref.Ref(false),
    switching: @ref.Ref(false),
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
    dirty_gen: @ref.Ref(0),
    writer: @ref.Ref(writer),
    pending: @ref.Ref(None),
    persist_lock: @async.Mutex(),
  }
}

///|
/// 测试专用泵：真实服务器里 run_webui 有一个 120ms 的环驱动器，handler 里的
/// 「等已入队动作归约完」要靠它；并发测试用更短的 tick 复刻同一形状。
fn web_test_spawn_pump(
  group : @async.TaskGroup[Unit],
  agent : @runtime.Agent,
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
}

///|
/// 数一个会话文件里的 header 行数（`"type":"session"` 开头的行）。
fn web_test_count_headers(text : String) -> Int {
  let mut count = 0
  for line in text.split("\n") {
    if line.contains("\"type\":\"session\"") {
      count = count + 1
    }
  }
  count
}

///|
/// 数一段文本里子串出现的次数（split 计数，不玩索引切片 —— 中文多字节下
/// find 的下标与视图切片单位不一致会重复计数）。
fn web_test_count_contains(text : String, needle : String) -> Int {
  text.split(needle).length() - 1
}

///|
async fn web_test_read(path : String) -> String {
  @utf8.decode_lossy(
    (@fs.read_file(path) catch { _ => abort("missing " + path) }).binary(),
  )
}

///|
async test "M-1：/api/new 之后响应 id == 文件名 id == header id == state.session_id，按响应 id 能找回" {
  let agent_dir = "_build/webui-test/m1"
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  // 旧会话：已有一条问答并落盘。
  let old_paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let agent = web_test_agent(old_paths.id, old_paths.file)
  let (old_writer, _) = @session.SessionWriter::new(old_paths.file, old_paths.id).flush(agent.state) catch {
    err => abort(err.to_string())
  }
  let shared = web_test_shared(Some(old_writer))
  // 复刻 run_webui 的 observer 接线（writer 换新只在 reset 归约之后）。
  agent.observe(action => {
    match action {
      @action.ConversationReset(_) => web_on_reset(shared)
      _ => ()
    }
  })
  let response = web_new_session(shared, agent, agent_dir, "/web/cwd")
  // 响应 id 就是文件名里的 id。
  assert_eq(@session.session_id_from_path(response.file), response.id)
  // reset 入队后、归约前：writer 还是旧的（落盘器此刻 flush 也只会写旧文件）。
  assert_true(shared.writer.val is Some(_))
  assert_eq(shared.writer.val.unwrap().file, old_paths.file)
  // 环驱动器跑到没东西可做：reset 归约 → observer 换 writer。
  agent.run()
  let current = shared.writer.val.unwrap()
  assert_eq(current.file, response.file)
  assert_eq(current.session_id, response.id)
  assert_eq(agent.state.session_id, response.id)
  assert_true(shared.pending.val is None)
  // 新会话第一条消息落盘：header 里的 id 必须就是响应 id。
  agent.send(@action.UserMessage({ text: "新会话的问题", content: [] }))
  let (w2, _) = current.flush(agent.state) catch { err => abort(err.to_string()) }
  let _ = w2
  let header = web_test_read(response.file).split("\n").collect()[0]
  assert_true(header.contains("\"id\":\"" + response.id + "\""))
  // 按响应 id 找回文件 —— 这是 R4 M-1 的 NotFound 场景。
  let dir = match response.file.rev_find("/") {
    Some(i) => response.file[:i].to_owned()
    None => abort("no dir")
  }
  let found = @session.find_file_by_id(dir, response.id)
  assert_eq(found.unwrap_or(""), response.file)
  // 新文件里没有旧对话。
  let text = web_test_read(response.file)
  assert_false(text.contains("旧会话的问题"))
  assert_false(text.contains("旧会话的回答"))
  assert_true(text.contains("新会话的问题"))
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
}

///|
async test "m-1：换会话窗口期（reset 已入队未归约）落盘器不 flush；新 writer 只写新会话" {
  let agent_dir = "_build/webui-test/m1race"
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  let old_paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let agent = web_test_agent(old_paths.id, old_paths.file)
  // 旧会话**还没落盘**（回合刚结束，dirty=true，400ms 轮询还没醒）—— 这正是
  // R4 m-1 的竞争窗口：「idle 后立刻点新会话」。
  let shared = web_test_shared(Some(@session.SessionWriter::new(old_paths.file, old_paths.id)))
  shared.dirty.val = true
  agent.observe(action => {
    match action {
      @action.ConversationReset(_) => web_on_reset(shared)
      _ => ()
    }
  })
  let response = web_new_session(shared, agent, agent_dir, "/web/cwd")
  // /api/new 自己把旧会话 flush 掉了，dirty 清掉，新 writer 挂起。
  assert_false(shared.dirty.val)
  assert_true(shared.pending.val is Some(_))
  assert_eq(shared.writer.val.unwrap().file, old_paths.file)
  let old_text = web_test_read(old_paths.file)
  assert_true(old_text.contains("旧会话的问题"))
  assert_true(old_text.contains("旧会话的回答"))
  // 模拟 400ms 落盘器在窗口期醒来：复刻 run_webui 里的分支 —— pending 挂起
  // 时跳过，不 flush。如果这里 flush 了 shared.writer（旧 writer）倒是无害，但
  // 旧代码是直接把 writer 换成新的再 flush → 旧对话整段进新文件。
  let poller_would_flush = shared.dirty.val && shared.pending.val is None
  assert_false(poller_would_flush)
  // 环跑起来：reset 归约，observer 换 writer，dirty 重新置真（新会话要落 header）。
  agent.run()
  assert_true(shared.dirty.val)
  assert_eq(shared.writer.val.unwrap().file, response.file)
  // 落盘器现在 flush：新文件只有新会话的 header。
  let next = persist(shared.writer.val, agent)
  shared.writer.val = next
  let new_text = web_test_read(response.file)
  assert_true(new_text.contains("\"id\":\"" + response.id + "\""))
  assert_false(new_text.contains("旧会话"))
  // 新会话来一条消息再 flush：还是只在新文件。
  agent.send(@action.UserMessage({ text: "新会话的问题", content: [] }))
  let next2 = persist(shared.writer.val, agent)
  shared.writer.val = next2
  let new_text2 = web_test_read(response.file)
  assert_true(new_text2.contains("新会话的问题"))
  assert_false(new_text2.contains("旧会话"))
  // 旧文件没有被新会话的消息污染。
  let old_text2 = web_test_read(old_paths.file)
  assert_false(old_text2.contains("新会话的问题"))
  assert_eq(old_text2, old_text)
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
}

///|
async test "m-1：落盘器 persist 途中 writer 被 observer 换掉 → 不把新 writer 覆盖回旧的" {
  // 复刻 run_webui 轮询器回写 writer 的守卫：persist 回来时 writer 的文件变了就不回写。
  let agent_dir = "_build/webui-test/m1poll"
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  let old_paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let agent = web_test_agent(old_paths.id, old_paths.file)
  let (old_writer, _) = @session.SessionWriter::new(old_paths.file, old_paths.id).flush(agent.state) catch {
    err => abort(err.to_string())
  }
  let shared = web_test_shared(Some(old_writer))
  agent.observe(action => {
    match action {
      @action.ConversationReset(_) => web_on_reset(shared)
      _ => ()
    }
  })
  // 轮询器取走当前 writer 开始 persist……
  let taken = shared.writer.val
  let _response = web_new_session(shared, agent, agent_dir, "/web/cwd")
  agent.run()
  // ……persist 期间（真实场景是 await 文件 IO）observer 已经换了 writer。
  assert_false(shared.writer.val.unwrap().file == old_paths.file)
  let next = persist(taken, agent)
  // 回写守卫：文件不同 → 不回写。
  let still_current = match (taken, shared.writer.val) {
    (Some(a), Some(b)) => a.file == b.file
    (None, None) => true
    _ => false
  }
  if still_current {
    shared.writer.val = next
  }
  assert_eq(shared.writer.val.unwrap().file, _response.file)
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
}

///|
async test "m-4：侧栏 /api/sessions 的 time 是真实年月，不是 1970" {
  // R4 W1：文件名 2026-12-30T13-11-41-507Z 的会话，侧栏给 "1970-01-21T19-37-16-348Z"。
  @fs.rmdir("_build/webui-test/m4", recursive=true) catch { _ => () }
  let a = @session.new_session_paths("_build/webui-test/m4", "/web/cwd", 1798636348500L)
  let b = @session.new_session_paths("_build/webui-test/m4", "/web/cwd", 1798636348500L)
  // new_session_paths 只算路径不建目录；侧栏读的是会话目录本身。
  let dir = match a.file.rev_find("/") {
    Some(i) => a.file[:i].to_owned()
    None => abort("no dir")
  }
  @sys.mkdir_p(dir) catch { _ => abort("mkdir") }
  @fs.write_file(a.file, "{\"type\":\"session\"}\n") catch {
    _ => abort("write a")
  }
  // 让 b 比 a 晚一点：排序新的在前。
  @async.sleep(15)
  @fs.write_file(b.file, "{\"type\":\"session\"}\n") catch { _ => abort("write b") }
  let list = web_session_list(dir)
  assert_true(list.contains("\"id\":\"" + a.id + "\""))
  assert_true(list.contains("\"id\":\"" + b.id + "\""))
  // 新的在前。
  assert_true(list.find(b.id) < list.find(a.id))
  // 年份是当下，不是 1970。
  if list.contains("1970-") {
    abort("侧栏 time 还是 1970：\{list}")
  }
  let stamp = @session.file_timestamp(@sys.now())
  let year = stamp[:4].to_string()
  if !list.contains("\"time\":\"" + year + "-") {
    abort("time 不是 \{year}：\{list}")
  }
  @fs.rmdir("_build/webui-test/m4", recursive=true) catch { _ => () }
}

///|
/// R5-M1 探针 1：20 个 `/api/new` 真并发 —— 每个 ok 响应 id 都有对应文件、
/// 文件里恰好 1 条 header，旧文件不被重复写。
async test "R5-M1：20 并发 /api/new —— 响应 id 全部有文件、无重复 header、旧文件不双写" {
  let agent_dir = "_build/webui-test/r5m1-parallel"
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  let old_paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let agent = web_test_agent(old_paths.id, old_paths.file)
  // 旧会话已落盘（1 header + 一问一答）。
  let (old_writer, _) = @session.SessionWriter::new(old_paths.file, old_paths.id).flush(agent.state) catch {
    err => abort(err.to_string())
  }
  let old_text_before = web_test_read(old_paths.file)
  assert_eq(web_test_count_headers(old_text_before), 1)
  let shared = web_test_shared(Some(old_writer))
  agent.observe(action => {
    match action {
      @action.ConversationReset(_) => web_on_reset(shared)
      _ => ()
    }
  })
  let stop = @ref.Ref(false)
  let results : @ref.Ref[Array[@session.SessionPaths]] = @ref.Ref([])
  @async.with_task_group(group => {
    web_test_spawn_pump(group, agent, stop)
    // 20 个真并发的 /api/new：各自在任务组里跑 web_new_session（内部要抢锁、
    // 真写文件）。
    for _i in 0..<20 {
      group.spawn_bg(async fn() {
        let paths = web_new_session(shared, agent, agent_dir, "/web/cwd")
        results.val.push(paths)
      })
    }
    while results.val.length() < 20 {
      @async.sleep(2)
    }
    // 等泵把最后一个 reset 归约、writer 换上。
    @async.sleep(30)
    stop.val = true
    @async.sleep(5)
  })
  // 铁律 1：20 个 ok 响应 id，每一个都能按 id 找回文件（R5-M1b 的 W1 形状）。
  let dir = match old_paths.file.rev_find("/") {
    Some(i) => old_paths.file[:i].to_owned()
    None => abort("no dir")
  }
  let seen : Array[String] = []
  for paths in results.val {
    let found = @session.find_file_by_id(dir, paths.id)
    assert_eq(found.unwrap_or(""), paths.file)
    let text = web_test_read(paths.file)
    // 每个文件恰好 1 条 header，header id == 文件名 id。
    assert_eq(web_test_count_headers(text), 1)
    assert_true(text.contains("\"id\":\"" + paths.id + "\""))
    if !seen.contains(paths.id) {
      seen.push(paths.id)
    }
  }
  // 合并语义：并发点击合并到同一个待切换会话，文件数 ≤ 响应数。
  let files = @sys.readdir(dir) catch { _ => abort("read_dir") }
  assert_true(files.length() >= seen.length())
  // 铁律 2：旧文件没有被重复写（R5-M1a 的 W2 形状）。
  let old_text_after = web_test_read(old_paths.file)
  assert_eq(web_test_count_headers(old_text_after), 1)
  // 消息记录只出现一次（W2 的重复消息形状；trace add 记录里 label/detail 会
  // 合法地复述同一文本，不能拿裸文本计数）。
  assert_eq(web_test_count_contains(old_text_after, "\"op\":\"message\""), 2)
  // 最终 state 与 writer 一致，且属于响应 id 集合。
  let last = results.val[results.val.length() - 1]
  assert_eq(agent.state.session_id, last.id)
  assert_eq(shared.writer.val.unwrap().file, last.file)
  assert_false(web_test_read(last.file).contains("旧会话的问题"))
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
}

///|
/// R5-M1 探针 2：连点 12 次 + 落盘器并发 tick（复刻 400ms 落盘器与点击交叠）——
/// 谁先谁后都只 flush 一次，旧文件不出双 header / 重复消息。
async test "R5-M1：连点 12 次 × 落盘器并发 —— 无双 header、消息不重复" {
  let agent_dir = "_build/webui-test/r5m1-doubleclick"
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  let old_paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let agent = web_test_agent(old_paths.id, old_paths.file)
  let (old_writer, _) = @session.SessionWriter::new(old_paths.file, old_paths.id).flush(agent.state) catch {
    err => abort(err.to_string())
  }
  let shared = web_test_shared(Some(old_writer))
  agent.observe(action => {
    match action {
      @action.ConversationReset(_) => web_on_reset(shared)
      _ => ()
    }
  })
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    web_test_spawn_pump(group, agent, stop)
    // 落盘器复刻 run_webui 的循环体，tick 压到 20ms 让它与点击高频交叠。
    group.spawn_bg(async fn() {
      while !stop.val {
        @async.sleep(20)
        if shared.dirty.val {
          if shared.pending.val is Some(_) {
            continue
          }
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
    // 以 ~35ms 间隔连点 12 次：点击与落盘器 tick 交叠，抢同一把锁。
    let mut last : @session.SessionPaths? = None
    for _i in 0..<12 {
      let paths = web_new_session(shared, agent, agent_dir, "/web/cwd")
      last = Some(paths)
      @async.sleep(35)
    }
    @async.sleep(30)
    stop.val = true
    @async.sleep(5)
    let _ = last
  })
  // 旧文件：仍然只有 1 条 header，一问一答各出现一次（W2 的双 header 形状）。
  let old_text = web_test_read(old_paths.file)
  assert_eq(web_test_count_headers(old_text), 1)
  assert_eq(web_test_count_contains(old_text, "\"op\":\"message\""), 2)
  // 每个新建会话文件都存在且恰好 1 条 header。
  let dir = match old_paths.file.rev_find("/") {
    Some(i) => old_paths.file[:i].to_owned()
    None => abort("no dir")
  }
  for file in @sys.readdir(dir) catch { _ => abort("read_dir") } {
    let full = dir + "/" + file
    let text = web_test_read(full)
    assert_eq(web_test_count_headers(text), 1)
    // header id == 文件名 id。
    let file_id = @session.session_id_from_path(full)
    assert_true(text.contains("\"id\":\"" + file_id + "\""))
  }
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
}

///|
/// R5-M1 探针 3：persist 途中到达的 user 不丢 —— 消息在 /api/new 的收尾
/// flush 完成时才入队（观察 SessionPersisted 注入），代次校验让它进旧文件。
async test "R5-M1：persist 途中到达的 user 进旧文件，不被 dirty=false 吞掉" {
  let agent_dir = "_build/webui-test/r5m1-tail"
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(agent_dir) catch { _ => abort("mkdir") }
  let old_paths = @session.new_session_paths(agent_dir, "/web/cwd", 1792919052000L)
  let agent = web_test_agent(old_paths.id, old_paths.file)
  let (old_writer, _) = @session.SessionWriter::new(old_paths.file, old_paths.id).flush(agent.state) catch {
    err => abort(err.to_string())
  }
  let shared = web_test_shared(Some(old_writer))
  // 注入器：第一次落盘回执（reduce_inline 在 web_new_session 的收尾 flush 之后
  // 触发）时，模拟「persist 途中到达」的一条 user。
  let injected = @ref.Ref(false)
  agent.observe(action => {
    match action {
      @action.UserMessage(_) => web_mark_dirty(shared)
      @action.ConversationReset(_) => web_on_reset(shared)
      @action.SessionPersisted(_) =>
        if !injected.val {
          injected.val = true
          agent.enqueue(
            @action.UserMessage({ text: "persist 途中到达的消息", content: [] }),
          )
        }
      @action.ToolResult(_)
      | @action.CompactDone(_)
      | @action.TurnEnd => web_mark_dirty(shared)
      _ => ()
    }
  })
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    web_test_spawn_pump(group, agent, stop)
    let response = web_new_session(shared, agent, agent_dir, "/web/cwd")
    @async.sleep(20)
    stop.val = true
    @async.sleep(5)
    // 旧文件：2 条 header 以内（只可能是 1），注入的消息已落盘且只出现一次。
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    // 旧会话 2 条 + 注入 1 条 = 3 条消息记录（注入的消息只落一次）。
    assert_eq(web_test_count_contains(old_text, "\"op\":\"message\""), 3)
    // 新文件：header 已就位、没有旧对话泄漏。
    let new_text = web_test_read(response.file)
    assert_eq(web_test_count_headers(new_text), 1)
    assert_false(new_text.contains("persist 途中到达的消息"))
    assert_false(new_text.contains("旧会话"))
    let _ = response
  })
  @fs.rmdir(agent_dir, recursive=true) catch { _ => () }
}

///|
/// R6-m2：Web UI 泵的自动压缩 —— run() 返回（环彻底停下来）后判一次。
/// 修前泵只跑环不判阈值，Web UI 长会话只能手敲 /compact。
async test "R6-m2：web_pump_tick 在回合停下后触发自动压缩" {
  // 超阈值形状：context_window=1000（reserve 钳到 200 → 阈值 800），
  // 最后一条 assistant 的 usage total = 900。
  let big_state = {
    let (state, _) = @loop.reduce(
      web_test_state("s-r6m2", "/tmp/r6m2.jsonl"),
      @action.PromptInit({ system_prompt: "你是助手", tools: [] }),
      1L,
    )
    let (state, _) = @loop.reduce(state, @action.ModelInit(web_test_model()), 2L)
    let (state, _) = @loop.reduce(
      state,
      @action.UserMessage({ text: "问题", content: [] }),
      3L,
    )
    let (state, _) = @loop.reduce(state, @action.LlmStarted, 4L)
    let (state, _) = @loop.reduce(
      state,
      @action.LlmDone({
        message: {
          content: [@message.Text("回答")],
          stop_reason: "stop",
          error_message: None,
          usage: Some({
            input_tokens: 850,
            output_tokens: 50,
            total_tokens: 900,
            cost_total: 0.01,
          }),
          timestamp: 5L,
        },
        node_id: None,
      }),
      5L,
    )
    let (state, _) = @loop.reduce(state, @action.TurnEnd, 6L)
    state
  }
  // 触发组：入队一条无害动作让泵跑环，跑完后判压缩 —— CompactRequest 会
  // 走完整一轮压缩（noop 表没有压缩实现：有切点回 CompactFailed，没切点
  // 回 CompactDone(0 条)），两者都会把 last_compaction 置位 —— 它就是
  // 「自动压缩发起了」的凭证。
  let agent = @runtime.Agent::new(big_state, @runtime.noop_effect_table(), fn() { 7L })
  agent.enqueue(@action.TurnEnd)
  web_pump_tick(agent, auto_compact=true)
  assert_true(agent.state.last_compaction is Some(_))
  assert_false(agent.state.compacting)
  // 对照组：占用低于阈值（usage 15）—— 同样的 tick 不发起压缩。
  let small_agent = web_test_agent("s-r6m2-ctl", "/tmp/r6m2-ctl.jsonl")
  small_agent.enqueue(@action.TurnEnd)
  web_pump_tick(small_agent, auto_compact=true)
  assert_true(small_agent.state.last_compaction is None)
  // enabled=false：超阈值也不自动压（手动 /compact 不受影响）。
  let off_agent = @runtime.Agent::new(big_state, @runtime.noop_effect_table(), fn() { 7L })
  off_agent.enqueue(@action.TurnEnd)
  web_pump_tick(off_agent, auto_compact=false)
  assert_true(off_agent.state.last_compaction is None)
}
