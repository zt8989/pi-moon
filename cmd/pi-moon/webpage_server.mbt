// Web UI 服务端 —— 交互模式的唯一界面（TUI 已移除，旧手写单文件页面已退役，
// 见 issue #45）。路由表（按匹配顺序）：
//
//   GET/HEAD  /chat, /chat/, /chat/<file>   → webpage_serve（webpage.mbt；302 / 200 + 严格 CSP）
//   GET/HEAD  /chat/<不存在的文件>           → 404（不落到其他路由）
//   GET/HEAD  / 与 /?...                    → 302 Location: /chat/
//   GET       /models                       → 协议桥：模型清单
//   POST      /anthropic/v1/messages        → 协议桥：SSE 流式对话
//   POST      /anthropic/v1/files           → 协议桥：附件上传
//   DELETE    /anthropic/v1/files/{id}      → 协议桥：删附件
//   POST/GET  /v1/tools/asr、/v1/tools/tts  → 501（页面语音入口占位）
//   POST      /api/abort                    → 200 {"ok":true}（中断兜底入口，见 README 已知缺口）
//   其他                                     → 404
//
// 线程模型：单线程事件循环。HTTP handler 与 agent 的 effect 在同一个循环里
// 交替执行，所以 handler 里直接 `agent.send` 是安全的；agent.observe 的回调
// 是同步的，只往桥队列里 append，/messages 的 SSE 连接再慢慢消费。

///|
async fn run_web_server(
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
  let _ = paths
  let _ = cwd
  let _ = tool_lookup
  let _ = ext_tools
  let shared : WebShared = {
    abort,
    bridge_events: @ref.Ref([]),
    dirty: @ref.Ref(false),
  }
  let writer : @ref.Ref[@session.SessionWriter?] = @ref.Ref(writer0)
  // action 流 → 桥队列；顺带标记「会话文件脏了」。
  agent.observe(action => {
    shared.bridge_events.val.push(action)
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
    // 会话落盘器：400ms 轮询脏标记，替代 TUI 时代的每回合落盘。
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
          "[pi-moon] Web UI: http://127.0.0.1:\{port}/chat  (Ctrl-C 退出)  tools=" +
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
            skills,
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
async fn web_handle(
  shared : WebShared,
  agent : @runtime.Agent,
  config : @provider.PiConfig,
  skills : Array[@context.Skill],
  request : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit raise {
  let path = request.path
  let verb = match request.meth {
    @http.Get => "GET"
    @http.Head => "HEAD"
    @http.Post => "POST"
    @http.Delete => "DELETE"
    @http.Put => "PUT"
    _ => "OTHER"
  }
  // ── chat-demo 页面（/chat 前缀）──
  // 先试页面静态文件；未命中（非页面路径）返回 false 交给下面的路由。
  let served = try {
    webpage_serve(conn, verb, path)
  } catch {
    _ => true
  }
  if served {
    return
  }
  // 根路径统一进新页面：/ → 302 /chat/（旧页面已退役；产物 index.html 用
  // 相对路径引资源，不能在 / 直服）。带查询串的根路径同款归一。
  if (verb == "GET" || verb == "HEAD") && (path == "/" || path.has_prefix("/?")) {
    conn.send_response(302, "Found", extra_headers={
      "Location": webpage_prefix() + "/",
    })
    conn.end_response()
    return
  }
  if path == "/models" {
    if verb == "GET" {
      bridge_models(conn, agent, config) catch { _ => () }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "GET /models")
    return
  }
  if path == "/anthropic/v1/messages" {
    if verb == "POST" {
      let body_bytes = body.read_all().binary() catch { _ => b"" }
      bridge_messages(conn, agent, shared, config, skills, request.headers, body_bytes) catch {
        _ => ()
      }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "POST /anthropic/v1/messages")
    return
  }
  if path == "/anthropic/v1/files" {
    if verb == "POST" {
      let body_bytes = body.read_all().binary() catch { _ => b"" }
      let ctype = header_get(request.headers, "content-type").unwrap_or("")
      bridge_file_upload(conn, ctype, body_bytes) catch { _ => () }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "POST /anthropic/v1/files")
    return
  }
  if path.has_prefix("/anthropic/v1/files/") {
    if verb == "DELETE" {
      bridge_file_delete(conn, path["/anthropic/v1/files/".length():].to_owned()) catch {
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
  // 中断兜底入口：新页面的「停止生成」只断开浏览器一侧的 fetch，内核回合
  // 会跑完本轮；脚本 / 调试从这里把 abort 标志置真（见 README 已知缺口）。
  if verb == "POST" && path == "/api/abort" {
    shared.abort.val = true
    agent.enqueue(@action.AbortRequest)
    web_json_ok(conn)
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
