// 会话 JSONL：编解码、增量 flush、回放、坏行容错。

///|
async fn session_test_path(name : String) -> String {
  // 夹具目录必须在这里建：@fs.write_file 不建父目录，干净 checkout 上
  // async 测试交错执行时可能先于任何 flush 跑到（M-D：201/201 曾依赖本机
  // 残留目录，干净树上直接崩）。
  @sys.mkdir_p("_build/session-test") catch {
    _ => ()
  }
  "_build/session-test/" + name + ".jsonl"
}

///|
async fn remove_file(path : String) -> Unit {
  @fs.remove(path) catch {
    _ => ()
  }
}

///|
fn session_state() -> @state.AgentState {
  @state.create_initial_state({
    system_prompt: "你是助手",
    provider_name: "demo",
    model_id: "demo-1",
    thinking_level: "high",
    tool_names: ["read"],
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: 120000L,
    session_id: "s-session",
    cwd: ".",
    session_path: "",
    trace: None,
  })
}

///|
fn session_tool() -> @action.PromptToolDefinition {
  {
    name: "read",
    description: "Read file contents",
    parameters: "{\"type\":\"object\"}",
  }
}

///|
fn session_model() -> @action.ModelSpec {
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
/// 跑到「一问一答完」的状态：prompt.init → model.init → user → llm.done → turn.end。
fn session_state_after_turn() -> @state.AgentState {
  let (state, _) = @loop.reduce(
    session_state(),
    @action.PromptInit({
      system_prompt: "你是助手",
      tools: [session_tool()],
    }),
    1L,
  )
  let (state, _) = @loop.reduce(state, @action.ModelInit(session_model()), 2L)
  let (state, _) = @loop.reduce(
    state,
    @action.UserMessage({ text: "你好", content: [], }),
    3L,
  )
  let (state, _) = @loop.reduce(state, @action.LlmStarted, 4L)
  let (state, _) = @loop.reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("你好呀")],
        stop_reason: "stop",
        error_message: None,
        usage: Some({
          input_tokens: 10,
          cache_read_tokens: 0,
          cache_creation_tokens: 0,
          output_tokens: 5,
          reasoning_tokens: 0,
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
  state
}

///|
test "消息编解码：四种 role 与全部内容块" {
  let messages : Array[@message.Message] = [
    @message.UserMsg({
      content: [
        @message.Text("看看这个"),
        @message.Thinking("想一下"),
        @message.Image("data:image/png;base64,AAA"),
      ],
      timestamp: 1L,
      compaction_summary: false,
      tokens_before: 0,
    }),
    @message.AssistantMsg({
      content: [
        @message.Text("我读一下"),
        @message.ToolCallBlock({
          id: "c1",
          name: "read",
          arguments: "{\"path\":\"a\"}",
        }),
      ],
      stop_reason: "toolUse",
      error_message: Some("boom"),
      usage: Some({
        input_tokens: 1,
        cache_read_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens: 2,
        reasoning_tokens: 0,
        total_tokens: 3,
        cost_total: 0.5,
      }),
      timestamp: 2L,
    }),
    @message.ToolResultMsg({
      tool_call_id: "c1",
      tool_name: "read",
      content: [@message.Text("文件内容")],
      is_error: false,
      timestamp: 3L,
    }),
    @message.SystemMsg({
      role: "developer",
      content: "中途加的规则",
      sections: [("rules", "别乱删文件")],
      source: Some("test"),
      timestamp: 4L,
    }),
  ]
  for message in messages {
    let json = encode_message(message)
    let text = json.stringify()
    let parsed = @json.parse(text) catch {
      _ => abort("encode produced invalid JSON")
    }
    assert_eq(decode_message(parsed), Some(message))
  }
}

///|
test "节点编解码：可选字段与 message 一起往返" {
  let tree = @trace.create_trace_tree("s-x")
  let (_tree, node) = @trace.append_node(
    tree,
    None,
    @trace.ToolResultNode,
    @trace.Ok,
    "tool.result: 读完了",
    10L,
    detail="完整内容",
    meta=[("tool", "read")],
    message=@message.tool_result_message(
      { id: "c1", name: "read", arguments: "{}", },
      "内容",
      false,
      10L,
    ),
    ended_at=11L,
  )
  let encoded = encode_node(node)
  let parsed = @json.parse(encoded.stringify()) catch {
    _ => abort("encode produced invalid JSON")
  }
  let decoded = match decode_node(parsed) {
    Some(decoded) => decoded
    None => abort("decode failed")
  }
  assert_eq(decoded, node)
  assert_eq(@trace.node_seq(node.id), 1)
}

///|
async test "flush → load：messages / trace / 装载段都能重建，且重复 flush 不写重复行" {
  let path = session_test_path("basic")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (writer, cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  assert_eq(
    cursor,
    @trace.node_seq(state.trace.order[state.trace.order.length() - 1]),
  )
  let text = (@fs.read_file(path) catch { _ => abort("file missing") }).binary()
  let lines = @utf8.decode_lossy(text).split("\n").count()
  // 第一次 flush 之后：prompt.init + model.init + add 节点 + message 行。
  assert_true(lines > 4)
  // 再 flush 一次：没有新内容 → 行数不变。
  let (_writer, cursor2) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  assert_eq(cursor2, cursor)
  let text2 = (@fs.read_file(path) catch { _ => abort("file missing") }).binary()
  let lines2 = @utf8.decode_lossy(text2).split("\n").count()
  assert_eq(lines2, lines)

  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  assert_eq(loaded.messages, state.messages)
  assert_eq(loaded.trace, state.trace)
  assert_eq(loaded.persisted_seq, cursor)
  match loaded.prompt {
    Some(prompt) => {
      assert_eq(prompt.system_prompt, "你是助手")
      assert_eq(prompt.tools.length(), 1)
      assert_eq(prompt.tools[0].parameters, "{\"type\":\"object\"}")
    }
    None => abort("prompt.init missing")
  }
  match loaded.model {
    Some(model) => {
      assert_eq(model.provider, "demo")
      assert_eq(model.thinking_level, "high")
      assert_eq(model.context_window, 1000)
      assert_true(model.capabilities.developer_role)
    }
    None => abort("model.init missing")
  }
  remove_file(path)
}

///|
async test "pending 节点：先 add 后 close，回放出来是闭合的" {
  let path = session_test_path("pending")
  remove_file(path)
  let state = session_state_after_turn()
  let (tree, pending) = @trace.append_node(
    state.trace,
    state.trace.tip_id,
    @trace.ToolCallNode,
    @trace.Pending,
    "tool.call: read",
    20L,
    detail="{}",
    meta=[("tool", "read")],
  )
  let state = { ..state, trace: tree, }
  let writer = SessionWriter::new(path, "s-session")
  let (writer, cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let closed = @trace.patch_node(
    state.trace,
    pending.id,
    status=@trace.Ok,
    ended_at=21L,
  )
  let state = { ..state, trace: closed, }
  let (_writer, cursor2) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  assert_eq(cursor2, cursor)
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  match loaded.trace.nodes.get(pending.id) {
    Some(node) => {
      assert_eq(node.status, @trace.Ok)
      assert_eq(node.ended_at, Some(21L))
    }
    None => abort("pending node missing")
  }
  remove_file(path)
}

///|
async test "恢复继续写：游标接上，不重写历史" {
  let path = session_test_path("restore")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (_writer, _cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let before = (@fs.read_file(path) catch { _ => abort("file missing") }).binary()
  let before_lines = @utf8.decode_lossy(before).split("\n").count()
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  let restored = SessionWriter::restored(path, loaded)
  let (_restored, _cursor) = restored.flush(state) catch {
    err => abort(err.to_string())
  }
  let after = (@fs.read_file(path) catch { _ => abort("file missing") }).binary()
  let after_lines = @utf8.decode_lossy(after).split("\n").count()
  assert_eq(after_lines, before_lines)
  remove_file(path)
}

///|
async test "坏行（崩溃截断）跳过，不影响前面的记录" {
  let path = session_test_path("badline")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (_writer, _cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  @fs.write_file(
    path,
    "{\"op\":\"message\",\"mess",
    append=true,
    create_mode=OpenOrCreate,
  )
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  assert_eq(loaded.messages, state.messages)
  remove_file(path)
}

///|
async test "会话路径：pi 同形命名（sessions/ 布局）、--continue 取最新、id 从文件名来" {
  let dir = "_build/session-test/dir"
  @fs.rmdir(dir, recursive=true) catch {
    _ => ()
  }
  @fs.mkdir(dir, recursive=true)
  @fs.write_file(dir + "/100.jsonl", "{}\n")
  @fs.write_file(dir + "/200.jsonl", "{}\n")
  assert_eq(latest_session(dir), Some(dir + "/200.jsonl"))
  assert_eq(session_id_from_path(dir + "/200.jsonl"), "200")
  assert_eq(new_session_path(dir, 1234L), dir + "/1234.jsonl")
  // pi 形状的文件名：`<ISO 时间戳>_<id>.jsonl`，id 取最后一个下划线之后。
  assert_eq(
    session_id_from_path(dir + "/2026-10-25T05-42-16-901Z_abc.jsonl"),
    "abc",
  )
  // cwd 编码与 pi 同一规则。
  let _sep = Char::from_int(92).to_string()
  let sep = Char::from_int(92).to_string()
  assert_eq(
    encode_cwd("C:" + sep + "Users" + sep + "me" + sep + "proj"),
    "--C--Users-me-proj--",
  )
  // UUIDv7 的形状与版本位。
  let id = new_session_id(1792919052172L)
  assert_eq(id.length(), 36)
  assert_true(id.get_char(14) == Some('7'))
  assert_true(id.get_char(19) == Some('8') || id.get_char(19) == Some('9') ||
  id.get_char(19) == Some('a') || id.get_char(19) == Some('b'))
  // 新布局：sessions/<cwd 编码>/<时间戳>_<id>.jsonl。
  let paths = new_session_paths(dir, "/a/b", 1792919052172L)
  assert_true(paths.file.has_prefix(dir + "/sessions/"))
  assert_true(paths.file.contains("--a-b--/"))
  assert_true(paths.file.has_suffix(".jsonl"))
  // 文件名里的 id 就是 paths.id（文件身份 = 会话身份）。
  assert_eq(session_id_from_path(paths.file), paths.id)
  @fs.rmdir(dir, recursive=true) catch {
    _ => ()
  }
}

///|
async test "旧 traces/ 默认不读：按 id 解析只找 sessions/（Owner 决定，锁定）" {
  let root = "_build/session-test/legacy"
  @fs.rmdir(root, recursive=true) catch {
    _ => ()
  }
  // 只在旧 traces/ 下放一个 id 匹配的文件：解析必须 NotFound，不回落旧目录。
  let encoded = encode_cwd("/a/b")
  @fs.mkdir(root + "/traces/" + encoded, recursive=true)
  @fs.write_file(
    root + "/traces/" + encoded + "/2026-12-30T00-00-00-000Z_legacy-id.jsonl",
    "{}\n",
  )
  let result = resolve_session_paths(root, "/a/b", "legacy-id") catch {
    err => {
      assert_true(err is SessionError::NotFound(_))
      @fs.rmdir(root, recursive=true) catch {
        _ => ()
      }
      return
    }
  }
  abort("不该找到: " + result.file)
}

///|
async test "tools.changed 落盘：恢复出当前工具集，head 仍是装载时那批" {
  let path = session_test_path("tools")
  remove_file(path)
  let state = session_state_after_turn()
  let grep_tool : @action.PromptToolDefinition = {
    name: "grep",
    description: "Search file contents",
    parameters: "{\"type\":\"object\"}",
  }
  let current = [session_tool(), grep_tool]
  // 先落一次盘：prompt.init 记的是**装载时**那批（read）。
  let writer = SessionWriter::new(path, "s-session")
  let (writer, _cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let (state, _) = @loop.reduce(state, @action.ToolsChanged(current), 30L)
  // 请求发起：把差额声明进消息流（同时写进会话的 message 记录）。
  let (state, _) = @loop.reduce(state, @action.AgentRun(None), 31L)
  let (_writer, _cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  assert_eq(loaded.tools, Some(current))
  match loaded.prompt {
    Some(prompt) => assert_eq(prompt.tools, [session_tool()])
    None => abort("prompt.init missing")
  }
  // 恢复出来的 writer 已经知道当前工具集，不会把 tools.changed 再写一遍。
  let before = (@fs.read_file(path) catch { _ => abort("file missing") }).binary()
  let before_lines = @utf8.decode_lossy(before).split("\n").count()
  let restored = SessionWriter::restored(path, loaded)
  let (_restored, _cursor) = restored.flush(state) catch {
    err => abort(err.to_string())
  }
  let after = (@fs.read_file(path) catch { _ => abort("file missing") }).binary()
  let after_lines = @utf8.decode_lossy(after).split("\n").count()
  assert_eq(after_lines, before_lines)
  remove_file(path)
}

///|
async test "压缩落盘：写一条 compact 记录，回放出来就是压缩后的历史" {
  let path = session_test_path("compact")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (writer, _cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  // 压缩：整份换掉 messages，并推进代数（落盘器据此写 compact 记录）。
  let summary = @compact.build_summary_message("压缩后的摘要", 100, 9L)
  let compacted = {
    ..state,
    messages: [summary],
    compaction_epoch: state.compaction_epoch + 1,
  }
  let (_writer, _cursor) = writer.flush(compacted) catch {
    err => abort(err.to_string())
  }
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  // 回放遇到 compact 就重置 messages：旧 message 记录作废。
  assert_eq(loaded.messages.length(), 1)
  assert_true(@compact.is_summary_message(loaded.messages[0]))
  assert_eq(
    @compact.summary_body(loaded.messages[0]),
    Some("压缩后的摘要"),
  )
  // 再追加一句：从压缩后的长度继续增量，不重写历史。
  let next_state = {
    ..compacted,
    messages: compacted.messages.add([@message.user_message("接着说", 10L)]),
  }
  let (next_writer, _cursor) = SessionWriter::restored(
    path,
    loaded,
  ).flush(next_state) catch {
    err => abort(err.to_string())
  }
  let reloaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  assert_eq(reloaded.messages.length(), 2)
  assert_eq(reloaded.messages[1], @message.user_message("接着说", 10L))
  let _ = next_writer
  remove_file(path)
}

///|
async test "UI 事件不落盘：随便翻页滚动，flush 前后文件一个字都不多" {
  let path = session_test_path("ui-events")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (writer, cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let line_count = async fn(p : String) -> Int32 {
    let text = (@fs.read_file(p) catch { _ => abort("file missing") }).binary()
    @utf8.decode_lossy(text).split("\n").count()
  }
  let session_lines = line_count(path)
  // 一串界面操作：翻页、滚动、开面板、移选中、关面板。
  let events : Array[@action.AgentAction] = [
    @action.Ui(@action.PageToggled),
    @action.Ui(@action.Scrolled(@action.UiTrace, 12)),
    @action.Ui(
      @action.PickerOpened({
        kind: @action.ThinkingPicker,
        title: "思考级别",
        items: [],
        selected: 0,
      }),
    ),
    @action.Ui(@action.PickerMoved(2)),
    @action.Ui(@action.PickerClosed),
    @action.Ui(@action.ScrollEnd(@action.UiTrace)),
    @action.Ui(@action.PageToggled),
    @action.Ui(@action.ExpandToggled),
  ]
  let mut current = state
  for event in events {
    let (next, _) = @loop.reduce(current, event, 999L)
    current = next
  }
  let (_writer, cursor_after) = writer.flush(current) catch {
    err => abort(err.to_string())
  }
  assert_eq(cursor_after, cursor)
  assert_eq(line_count(path), session_lines)
  remove_file(path)
}

///|
test "Q2：encode_cwd 与 pi 逐字符一致 —— 空格不再替换" {
  assert_eq(encode_cwd("/a/b c"), "--a-b c--")
  assert_eq(encode_cwd("/home/u/.guard-proj"), "--home-u-.guard-proj--")
}

///|
test "M-2：同一毫秒两次 new_session_id 必须不同（随机位不能是固定 seed 的常量）" {
  // R4 M-2：`Rand::chacha8()` 无参用固定默认 seed，每次 new_session_id 都
  // new 一个同 seed 生成器 → 随机 74 位恒为常量，id 退化为毫秒的纯函数。
  // 并行启动的两个进程落在同一毫秒就写进同一个文件。
  let now = 1792919052172L
  let ids : Array[String] = []
  for _ in 0..<64 {
    ids.push(new_session_id(now))
  }
  // 时间戳位必须全部相同（同一毫秒）—— 证明差异只来自随机位。
  for id in ids {
    assert_eq(id[:13], ids[0][:13])
  }
  let distinct = {
    let set = @ihm.HashMap::empty()
    let mut acc = set
    for id in ids {
      acc = acc.insert(id, true)
    }
    acc
  }
  assert_eq(distinct.size(), 64)
}

///|
async test "M-2：new_session_paths 同毫秒并发 → 两个不同文件；文件名 id == header id" {
  // 真实场景：两个进程同一毫秒启动，各自 new_session_paths；撞上就是双 header
  // 消息交叉写进同一个文件（R4 真机 12 次并行撞 1 次）。
  let dir = "_build/session-test/m2"
  @sys.mkdir_p(dir) catch { _ => abort("mkdir") }
  @fs.rmdir(dir, recursive=true) catch { _ => () }
  @sys.mkdir_p(dir) catch { _ => abort("mkdir") }
  let now = 1792919052172L
  let a = new_session_paths(dir, "/a/b", now)
  let b = new_session_paths(dir, "/a/b", now)
  assert_false(a.file == b.file)
  assert_false(a.id == b.id)
  // 各自写 header：文件名 id 与 header id 一致，两个文件互不串。
  let state = session_state()
  let wa = SessionWriter::new(a.file, a.id)
  let wb = SessionWriter::new(b.file, b.id)
  let (_wa2, _) = wa.flush(state) catch { err => abort(err.to_string()) }
  let (_wb2, _) = wb.flush(state) catch { err => abort(err.to_string()) }
  let ha = (@fs.read_file(a.file) catch { _ => abort("a missing") }).text()
  let hb = (@fs.read_file(b.file) catch { _ => abort("b missing") }).text()
  let header_a = ha.split("\n").collect()[0]
  let header_b = hb.split("\n").collect()[0]
  assert_true(header_a.contains("\"id\":\"" + a.id + "\""))
  assert_true(header_b.contains("\"id\":\"" + b.id + "\""))
  assert_eq(session_id_from_path(a.file), a.id)
  assert_eq(session_id_from_path(b.file), b.id)
  assert_false(session_id_from_path(a.file) == session_id_from_path(b.file))
  @fs.rmdir(dir, recursive=true) catch { _ => () }
}

///|
/// 集成自 origin 的 trace_path 回归（原测试前提「sessions/ 与 traces/ 同名
/// 不同目录」随独立轨迹层级消失而失效）：规范布局下 load_session 从会话
/// JSONL 一把装回消息与轨迹，不需要也不能再单独指轨迹路径。
async test "load_session：规范布局一把装回消息与轨迹（原 trace_path 回归的替身）" {
  // 独立根目录：_build/session-test 是既有用例的共享区，那里有已知的
  // mkdir 竞态，别再给它们添一个并发建目录的。
  let root = "_build/session-trace-test"
  @sys.remove_dir(root) catch {
    _ => ()
  }
  let paths = new_session_paths(root, "web-test-cwd", @sys.now())
  let writer = SessionWriter::new(paths.file, paths.id)
  let (_writer, _cursor) = writer.flush(session_state_after_turn()) catch {
    err => abort(err.to_string())
  }
  let loaded = match load_session(paths.file, paths.id) {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  assert_eq(loaded.messages, session_state_after_turn().messages)
  assert_true(loaded.trace.order.length() > 0)
  @sys.remove_dir(root) catch {
    _ => ()
  }
}

// ─── 用量累计回放（#77） ───

///|
/// T-S3：encode/decode_usage 往返含新三键；旧 4 键 JSON 解码缺省 0。
test "usage 编解码：7 键往返；旧 4 键缺省 0" {
  let full : @message.Usage = {
    input_tokens: 104,
    cache_read_tokens: 7296,
    cache_creation_tokens: 50,
    output_tokens: 23,
    reasoning_tokens: 20,
    total_tokens: 7473,
    cost_total: 0.00024598,
  }
  let encoded = encode_usage(Some(full)).stringify()
  let parsed = @json.parse(encoded) catch {
    _ => abort("encode produced invalid JSON")
  }
  assert_eq(decode_usage(parsed), Some(full))
  // 修前文件的旧 4 键形状：三个新键缺省 0。
  let old = @json.parse(
    "{\"input_tokens\":10,\"output_tokens\":5,\"total_tokens\":15,\"cost_total\":0.01}",
  ) catch {
    _ => abort("fixture invalid")
  }
  assert_eq(
    decode_usage(old),
    Some({
      input_tokens: 10,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      output_tokens: 5,
      reasoning_tokens: 0,
      total_tokens: 15,
      cost_total: 0.01,
    }),
  )
  assert_eq(encode_usage(None), Json::null())
}

///|
/// 一条带 usage 的 assistant `message` 记录行。
fn assistant_record(
  text : String,
  input : Int,
  output : Int,
  total : Int,
  timestamp : Int,
) -> String {
  "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"" +
  text +
  "\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":{\"input_tokens\":" +
  input.to_string() +
  ",\"output_tokens\":" +
  output.to_string() +
  ",\"total_tokens\":" +
  total.to_string() +
  ",\"cost_total\":0.0},\"timestamp\":" +
  timestamp.to_string() +
  "}}"
}

///|
/// T-S1：message → compact{kept 尾巴带 usage, usage 摘要调用} → message。
/// 累计 = 全部 message 记录的 assistant usage + compact.usage；
/// compact.messages 里的 kept 尾巴不重复计。
async test "回放累计：message 逐条加 + compact.usage，kept 尾巴不重复计（T-S1）" {
  let path = session_test_path("usage-replay")
  remove_file(path)
  let compact_line = "{\"op\":\"compact\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"摘要\"}],\"timestamp\":10,\"compaction_summary\":true,\"tokens_before\":100},{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"kept\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":1,\"total_tokens\":11,\"cost_total\":0.0},\"timestamp\":11}],\"usage\":{\"input_tokens\":100,\"cache_read_tokens\":0,\"cache_creation_tokens\":0,\"output_tokens\":20,\"reasoning_tokens\":5,\"total_tokens\":120,\"cost_total\":0.2}}"
  @fs.write_file(
    path,
    [
      user_record("问题", 1),
      // message 记录：assistant in 10 / out 1 —— 后来被 compact 吞掉，
      // 但它计过费，累计不能丢。
      assistant_record("答", 10, 1, 11, 2),
      compact_line,
      assistant_record("新答", 7, 2, 9, 20),
    ].join("\n"),
  ) catch {
    err => abort(err.to_string())
  }
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  // in = 10（被吞的历史）+ 100（摘要）+ 7（新）= 117。
  assert_eq(loaded.usage.input_tokens, 117)
  // out = 1 + 20 + 2 = 23；compact.messages 里 kept 的 out 1 不重复计。
  assert_eq(loaded.usage.output_tokens, 23)
  assert_eq(loaded.usage.reasoning_tokens, 5)
  assert_eq(loaded.usage.cost_total, 0.2)
  assert_eq(loaded.messages.length(), 3)
  remove_file(path)
}

///|
/// T-S2：旧文件（usage 只有 4 键、compact 无 usage）回放不报错，新字段 0。
async test "回放累计：旧文件缺新键按 0（T-S2）" {
  let path = session_test_path("usage-old-file")
  remove_file(path)
  @fs.write_file(
    path,
    [
      user_record("问题", 1),
      // 旧口径：input_tokens 含缓存、无缓存分栏。
      "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"旧答\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":{\"input_tokens\":7400,\"output_tokens\":23,\"total_tokens\":7423,\"cost_total\":0.0011215},\"timestamp\":2}}",
      // 旧 compact：无顶层 usage。
      "{\"op\":\"compact\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"摘要\"}],\"timestamp\":10,\"compaction_summary\":true,\"tokens_before\":100}]}",
    ].join("\n"),
  ) catch {
    err => abort(err.to_string())
  }
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  // 只有 message 记录那条入账（compact 无 usage 可加）。
  assert_eq(loaded.usage.input_tokens, 7400)
  assert_eq(loaded.usage.output_tokens, 23)
  // 新字段缺键 → 0。
  assert_eq(loaded.usage.cache_read_tokens, 0)
  assert_eq(loaded.usage.reasoning_tokens, 0)
  remove_file(path)
}

///|
/// T-S4：SessionWriter 落盘 compact 记录带 usage，回放后累计含它（端到端）。
async test "落盘：compact 记录带摘要 usage，回放计回累计（T-S4）" {
  let path = session_test_path("usage-compact-write")
  remove_file(path)
  // 一问一答（usage in 10 / out 5）→ 压缩（摘要 in 100 / out 20）→ flush。
  let state = session_state_after_turn()
  // 先把对话那条（in 10 / out 5）落盘，再压缩 —— 与真实时序一致。
  let writer = SessionWriter::new(path, "s-session")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let summary = @compact.build_summary_message("压缩后的摘要", 100, 7L)
  let (state, _) = @loop.reduce(state, @action.CompactRequest(@compact.Manual), 7L)
  let (state, _) = @loop.reduce(
    state,
    @action.CompactDone({
      messages: [summary],
      summary: "压缩后的摘要",
      tokens_before: 100,
      summarized_count: 1,
      kept_count: 0,
      usage: Some({
        input_tokens: 100,
        cache_read_tokens: 0,
        cache_creation_tokens: 0,
        output_tokens: 20,
        reasoning_tokens: 5,
        total_tokens: 120,
        cost_total: 0.2,
      }),
    }),
    8L,
  )
  // 第二次 flush：写 compact 记录（带摘要 usage）。
  let (_writer, _cursor) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let text = @utf8.decode_lossy(
    (@fs.read_file(path) catch { _ => abort("file missing") }).binary(),
  )
  // compact 行带顶层 usage。
  let compact_lines : Array[String] = []
  for line in text.split("\n") {
    let line = line.to_owned()
    if line.contains("\"op\":\"compact\"") {
      compact_lines.push(line)
    }
  }
  assert_true(compact_lines.length() == 1)
  assert_true(compact_lines[0].contains("\"usage\":{\"input_tokens\":100"))
  // 回放：累计 = 对话那条（10/5/0.01）+ 摘要那条（100/20/0.2）。
  let loaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("load failed")
  }
  assert_eq(loaded.usage.input_tokens, 110)
  assert_eq(loaded.usage.output_tokens, 25)
  assert_eq(loaded.usage.reasoning_tokens, 5)
  assert_true(
    (loaded.usage.cost_total - 0.21).abs() < 0.000000000001,
  )
  remove_file(path)
}
