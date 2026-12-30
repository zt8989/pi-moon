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
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
    writer: @ref.Ref(writer),
    next_writer: @ref.Ref(None),
  }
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
  assert_true(shared.next_writer.val is None)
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
  assert_true(shared.next_writer.val is Some(_))
  assert_eq(shared.writer.val.unwrap().file, old_paths.file)
  let old_text = web_test_read(old_paths.file)
  assert_true(old_text.contains("旧会话的问题"))
  assert_true(old_text.contains("旧会话的回答"))
  // 模拟 400ms 落盘器在窗口期醒来：复刻 run_webui 里的分支 —— next_writer 挂起
  // 时跳过，不 flush。如果这里 flush 了 shared.writer（旧 writer）倒是无害，但
  // 旧代码是直接把 writer 换成新的再 flush → 旧对话整段进新文件。
  let poller_would_flush = shared.dirty.val && shared.next_writer.val is None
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
