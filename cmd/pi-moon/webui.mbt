// Web UI 服务端 —— 见 webui_html.mbt 头注释（协议总览）。
//
// chat-demo 页面上线后路由分两套：
//   /chat/** 与 /anthropic/v1/*、/models → webpage.mbt / webpage_*.mbt（页面 + 协议桥）
//   /、/events、/api/*                   → 旧单文件页面（webui_html.mbt，逐步退役）

fn web_push(shared : WebShared, json : String) -> Unit {
  shared.events.val.push(json)
  // 队列防无限增长：页面长时间不在线时砍掉前半，base 记录绝对偏移，
  // SSE 消费方的 cursor 是绝对序号，不受影响。
  if shared.events.val.length() > 1600 {
    let drop = shared.events.val.length() - 800
    let remaining : Array[String] = []
    for i in drop..<shared.events.val.length() {
      remaining.push(shared.events.val[i])
    }
    shared.events.val = remaining
    shared.base.val = shared.base.val + drop
  }
}

///|
async fn run_webui(
  agent : @runtime.Agent,
  config : @provider.PiConfig,
  abort : @ref.Ref[Bool],
  writer0 : @session.SessionWriter?,
  paths : @session.SessionPaths?,
  cwd : String,
  active_tool_names : Array[String],
  system_prompt : String,
  skills : Array[@context.Skill],
  tool_lookup : (Array[String]) -> Array[@action.PromptToolDefinition],
  ext_tools : Array[@action.PromptToolDefinition],
) -> Unit {
  let _ = config
  let _ = system_prompt
  let shared : WebShared = {
    abort,
    events: @ref.Ref([]),
    bridge_events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
  }
  let writer : @ref.Ref[@session.SessionWriter?] = @ref.Ref(writer0)
  // action 流 → SSE 事件 + 桥队列；顺带标记「会话文件脏了」。
  agent.observe(action => {
    shared.bridge_events.val.push(action)
    match web_event(action, @sys.now()) {
      Some(json) => web_push(shared, json)
      None => ()
    }
    match action {
      @action.UserMessage(_) => {
        // 新回合开工：上一轮的中断标志清掉，否则 provider 一进来就自我掐断。
        shared.abort.val = false
        shared.dirty.val = true
      }
      @action.ToolResult(_)
      | @action.CompactDone(_)
      | @action.ConversationReset(_)
      | @action.TurnEnd => shared.dirty.val = true
      _ => ()
    }
  })
  // web_abort 要被 provider 闭包读到 —— 这里再包一层当前值同步已经完成
  // （abort 就是 main.mbt 传进来的同一个 Ref）。
  let _ = abort
  // 会话落盘器：400ms 轮询脏标记，替代 TUI 时代的每回合落盘。
  @async.with_task_group(group => {
  // 环驱动器：HTTP handler 只 enqueue，真正跑环在这里 —— agent.run() 内部
  // await 网络/进程时会yield，事件循环得以交替处理 SSE 与新请求。
  group.spawn_bg(async fn() {
    while true {
      if agent.pending() {
        agent.run()
      } else {
        @async.sleep(120)
      }
    }
  })
    group.spawn_bg(async fn() {
      while true {
        @async.sleep(400)
        if shared.dirty.val {
          shared.dirty.val = false
          let next = persist(writer.val, agent)
          writer.val = next
        }
      }
    })
    // 端口从 8787 起顺移，最多试 20 个。
    let mut server : @http.Server? = None
    let mut port = 8787
    while port < 8807 {
      server =
        try {
          Some(@http.Server(@socket.Addr::parse("127.0.0.1:\{port}")))
        } catch {
          _ => None
        }
      if server is Some(_) {
        break
      }
      port = port + 1
    }
    match server {
      None => {
        eprintln("error: 8787-8806 端口都被占用，起不了 Web UI")
        return
      }
      Some(server) => {
        eprintln(
          "[pi-moon] Web UI: http://127.0.0.1:\{port}  (Ctrl-C 退出)  tools=" +
          (if active_tool_names.is_empty() {
            "(none)"
          } else {
            active_tool_names.join(",")
          }),
        )
        server.run_forever(
          allow_failure=true,
        ) <| ((request, body, conn) => {
          web_handle(
            shared,
            agent,
            config,
            paths,
            cwd,
            skills,
            tool_lookup,
            ext_tools,
            writer,
            request,
            body,
            conn,
          ) catch {
            _ => ()
          }
        })
      }
    }
  })
}

///|
/// 读 POST body（带 Content-Length 时精确读，否则读到 EOF）。
async fn web_body(body : &@io.Reader) -> String {
  @utf8.decode_lossy(body.read_all().binary() catch { _ => b"" }) catch {
    _ => "JSON 解析失败"
  }
}

///|
async fn web_handle(
  shared : WebShared,
  agent : @runtime.Agent,
  config : @provider.PiConfig,
  paths : @session.SessionPaths?,
  cwd : String,
  skills : Array[@context.Skill],
  tool_lookup : (Array[String]) -> Array[@action.PromptToolDefinition],
  ext_tools : Array[@action.PromptToolDefinition],
  writer : @ref.Ref[@session.SessionWriter?],
  request : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit raise {
  let path = request.path
  let method = match request.meth {
    @http.Get => "GET"
    @http.Head => "HEAD"
    @http.Post => "POST"
    @http.Delete => "DELETE"
    @http.Put => "PUT"
    _ => "OTHER"
  }
  // ── chat-demo 页面 + 协议桥（新 Web UI）──
  // 先试页面静态文件（/chat 前缀），再试协议桥路径；都没命中落到旧路由。
  let served = try {
    webpage_serve(conn, method, path)
  } catch {
    _ => true
  }
  if served {
    return
  }
  let headers = request.headers
  if path == "/models" {
    if method == "GET" {
      bridge_models(conn, agent, config) catch { _ => () }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "GET /models")
    return
  }
  if path == "/anthropic/v1/messages" {
    if method == "POST" {
      let body_bytes = body.read_all().binary() catch { _ => b"" }
      bridge_messages(conn, agent, shared, skills, headers, body_bytes) catch {
        _ => ()
      }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "POST /anthropic/v1/messages")
    return
  }
  if path == "/anthropic/v1/files" {
    if method == "POST" {
      let body_bytes = body.read_all().binary() catch { _ => b"" }
      let ctype = header_get(headers, "content-type").unwrap_or("")
      bridge_file_upload(conn, ctype, body_bytes) catch { _ => () }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "POST /anthropic/v1/files")
    return
  }
  if path.has_prefix("/anthropic/v1/files/") {
    if method == "DELETE" {
      bridge_file_delete(conn, path["/anthropic/v1/files/".length():].to_string()) catch {
        _ => ()
      }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "DELETE /anthropic/v1/files/{id}")
    return
  }
  if path == "/v1/tools/asr" || path == "/v1/tools/tts" {
    bridge_fail(
      conn,
      501,
      "Not Implemented",
      "语音输入 / 朗读暂不可用：pi-moon 的 Web UI 还没有接语音模型。",
    )
    return
  }
  // ── 旧单文件页面（逐步退役）──
  if method == "GET" && (path == "/" || path.has_prefix("/?")) {
    conn.send_response(200, "OK", extra_headers={
      "Content-Type": "text/html; charset=utf-8",
    })
    conn.write_string(web_html())
    conn.end_response()
    return
  }
  if method == "GET" && path == "/events" {
    conn.send_response(200, "OK", extra_headers={
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      "Connection": "keep-alive",
    })
    conn.write_string("retry: 2000\n\n")
    conn.write_string("data: " + web_snapshot(agent.state) + "\n\n")
    conn.flush()
    let mut cursor = shared.base.val + shared.events.val.length()
    // 心跳 + 事件推送；断连时写不出去就收工（页面会自己重连）。
    let alive = true
    let mut ticks = 0
    while alive {
      @async.sleep(150)
      let events = shared.events.val
      let start = cursor - shared.base.val
      if start < events.length() {
        let mut i = start
        while i < events.length() {
          conn.write_string("data: " + events[i] + "\n\n")
          i = i + 1
        }
        conn.flush()
        cursor = events.length()
        ticks = 0
      } else {
        conn.write_string(": ping\n\n")
        conn.flush()
        ticks = ticks + 1
        // ~5 分钟没有新事件且没有任何写入错误：照常心跳（页面长期挂着）。
        let _ = ticks
      }
    }
    return
  }
  if method == "GET" && path == "/api/state" {
    conn.send_response(200, "OK", extra_headers={
      "Content-Type": "application/json",
    })
    conn.write_string(web_snapshot(agent.state))
    conn.end_response()
    return
  }
  if method == "GET" && path == "/api/sessions" {
    let list = match paths {
      Some(paths) => web_session_list(paths.session)
      None => "[]"
    }
    conn.send_response(200, "OK", extra_headers={
      "Content-Type": "application/json",
    })
    conn.write_string(list)
    conn.end_response()
    return
  }
  if method == "POST" && path == "/api/send" {
    let parsed = @json.parse(web_body(body)) catch { _ => @json.parse("false") }
    let text = match parsed {
      Object(fields) =>
        match fields.get("text") {
          Some(String(text)) => text
          _ => ""
        }
      _ => ""
    }
    let kind = match parsed {
      Object(fields) =>
        match fields.get("kind") {
          Some(String(kind)) => kind
          _ => "auto"
        }
      _ => "auto"
    }
    if text.is_empty() {
      conn.send_response(400, "Bad Request")
      conn.end_response()
      return
    }
    let expanded = expand_skill_input(text, skills) catch { _ => text }
    let queue_kind = match kind {
      "followup" => Some(@common.FollowUp)
      "steer" => Some(@common.Steer)
      _ => None
    }
    match queue_kind {
      Some(kind) =>
        agent.send(
          @action.QueueInput({ text: expanded, content: [], kind, }),
        )
      None =>
        if agent.state.phase == @common.Idle {
          agent.enqueue(@action.UserMessage({ text: expanded, content: [], }))
        } else {
          agent.send(
            @action.QueueInput({
              text: expanded,
              content: [],
              kind: @common.Steer,
            }),
          )
        }
    }
    web_json_ok(conn)
    return
  }
  if method == "POST" && path == "/api/abort" {
    shared.abort.val = true
    agent.enqueue(@action.AbortRequest)
    web_json_ok(conn)
    return
  }
  if method == "POST" && path == "/api/compact" {
    agent.enqueue(@action.CompactRequest(@compact.Manual))
    web_json_ok(conn)
    return
  }
  if method == "POST" && path == "/api/continue" {
    agent.enqueue(@action.TurnContinue)
    web_json_ok(conn)
    return
  }
  if method == "POST" && path == "/api/tools" {
    let parsed = @json.parse(web_body(body)) catch { _ => @json.parse("false") }
    let list = match parsed {
      Object(fields) =>
        match fields.get("tools") {
          Some(String(text)) => text
          _ => ""
        }
      _ => ""
    }
    let names = if list == "none" || list == "off" || list.is_empty() {
      []
    } else {
      split_tool_list(list)
    }
    let definitions = with_ext_tools(tool_lookup(names), ext_tools)
    agent.enqueue(@action.ToolsChanged(definitions))
    web_json_ok(conn)
    return
  }
  if method == "POST" && path == "/api/new" {
    match paths {
      None =>
        web_json_msg(conn, "{\"ok\":false,\"error\":\"当前未落盘，无法新建会话\"}")
      Some(paths) => {
        // 旧会话先落盘，再开新文件。
        let next = persist(writer.val, agent)
        writer.val = next
        let new_id = @session.new_session_id(@sys.now())
        agent.enqueue(@action.ConversationReset({ session_id: Some(new_id), }))
        writer.val = Some(
          @session.SessionWriter::new(paths.session, paths.trace, new_id),
        )
        web_json_msg(conn, "{\"ok\":true,\"id\":" + web_q(new_id) + "}")
      }
    }
    return
  }
  conn.send_response(404, "Not Found")
  conn.end_response()
}

///|
async fn web_json_ok(conn : @http.ServerConnection) -> Unit raise {
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "application/json",
  })
  conn.write_string("{\"ok\":true}")
  conn.end_response()
}

///|
async fn web_json_msg(conn : @http.ServerConnection, json : String) -> Unit raise {
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "application/json",
  })
  conn.write_string(json)
  conn.end_response()
}
