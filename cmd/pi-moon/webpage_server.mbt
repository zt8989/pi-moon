// Web UI 服务端 —— 交互模式的唯一界面（TUI 已移除，旧手写单文件页面已退役，
// 见 issue #45）。路由表（按匹配顺序）：
//
//   GET/HEAD  /chat, /chat/, /chat/<file>   → webpage_serve（webpage.mbt；302 / 200 + 严格 CSP）
//   GET/HEAD  /chat/<不存在的文件>           → 404（不落到其他路由）
//   GET/HEAD  / 与 /?...                    → 302 Location: /chat/
//   GET       /models                       → 协议桥：模型清单（default 按会话头取）
//   POST      /anthropic/v1/messages        → 协议桥：SSE 流式对话（x-pi-moon-session 绑定会话）
//   POST      /anthropic/v1/files           → 协议桥：附件上传
//   DELETE    /anthropic/v1/files/{id}      → 协议桥：删附件
//   POST/GET  /v1/tools/asr、/v1/tools/tts  → 501（页面语音入口占位）
//   POST      /api/abort                    → 定向中断：带 x-pi-moon-session 只中断该会话，
//                                             无头中断全部在跑的条目（脚本兜底）
//   DELETE    /api/sessions/{id}            → 页面删会话 = 解绑（#38）：移出注册表 +
//                                             索引墓碑，内核文件保留
//   GET       /api/skills                   → 技能清单（页面「+」菜单「插入技能」的
//                                             列表源，Cache-Control: no-store）
//   其他                                     → 404
//
// 线程模型：单线程事件循环 + 任务组。每个条目的回合由自己的驱动任务推进
// （web_turn_spawn），janitor 每 400ms 落盘 / 裁剪日志，HTTP handler 是条目
// 事件日志的读者 —— 连接断开只是读者走人，回合照跑、照常落盘。
// observer 的回调是同步的，只往条目日志 append；宿主（扩展 / 远程）的调用与
// emit 全部过 shared.host_lock 串行（行协议一次只有一条在途）。

///|
async fn run_web_server(
  agent0 : @runtime.Agent,
  config : @provider.PiConfig,
  abort0 : @ref.Ref[Bool],
  unattended0 : @ref.Ref[Bool],
  factory : WebAgentFactory,
  writer0 : @session.SessionWriter?,
  paths : @session.SessionPaths?,
  cwd : String,
  active_tool_names : Array[String],
  system_prompt : String,
  skills : Array[@context.Skill],
  tool_lookup : (Array[String]) -> Array[@action.PromptToolDefinition],
  ext_tools : Array[@action.PromptToolDefinition],
) -> Unit {
  let _ = cwd
  let _ = system_prompt
  let _ = tool_lookup
  let _ = ext_tools
  @async.with_task_group(group => {
    // 0 号条目：main 的启动 Agent（匿名）。无头请求落在这里；永不淘汰。
    // abort / unattended 都用 main 传入的同一个 Ref：agent0 的 hooks 也读它们
    // （评审 F1 的同源口径；unattended 无头请求有读者在读 → 算「有人看」）。
    let entry0 : KernelSession = {
      page_id: @ref.Ref(""),
      paths,
      writer: @ref.Ref(writer0),
      agent: agent0,
      abort: abort0,
      unattended: unattended0,
      events: @ref.Ref([]),
      base: @ref.Ref(0),
      readers: @ref.Ref([]),
      dirty: @ref.Ref(false),
      persisting: @ref.Ref(false),
      running: @ref.Ref(false),
      last_used: @ref.Ref(@sys.now()),
    }
    web_attach_observer(entry0)
    let shared : WebShared = {
      spawn: fn(task) { group.spawn_bg(task, allow_failure=true) },
      sessions: @ref.Ref([entry0]),
      registry_lock: @async.Mutex::Mutex(),
      session_root: if paths is Some(_) {
        Some(config.agent_dir)
      } else {
        None
      },
      bindings: @ref.Ref(
        match paths {
          Some(_) => web_bindings_load(config.agent_dir) catch { _ => [] }
          None => []
        },
      ),
      seed_data: web_saved_data(agent0.state, writer_seq(writer0)),
      factory,
      compaction_enabled: config.compaction.enabled,
    }
    // 索引指向 0 号文件时预设 page_id（-c / --session 起在页面会话的文件上）。
    web_prekey_zero(shared)
    // janitor：落盘 + 日志裁剪。持 registry_lock 遍历，与建 / 淘汰 / 解绑互斥，
    // 保证同一笔 flush 不会并发写同一对文件。
    group.spawn_bg(
      async fn() {
        while true {
          @async.sleep(400)
          shared.registry_lock.acquire()
          for entry in shared.sessions.val {
            if entry.dirty.val && !entry.persisting.val {
              entry.persisting.val = true
              entry.dirty.val = false
              web_persist_entry(entry)
              entry.persisting.val = false
            }
            web_trim_events(entry)
          }
          shared.registry_lock.release()
          // observer（同步上下文）攒下的通知：这里统一打到 stderr。
          if !web_notices.val.is_empty() {
            let lines = web_notices.val
            web_notices.val = []
            for line in lines {
              eprintln(line)
            }
          }
        }
      },
      allow_failure=true,
    )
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
          }) +
          "  session=" +
          (match entry0.paths {
            Some(paths) => paths.id
            None => "(不落盘)"
          }),
        )
        server.run_forever(
          allow_failure=true,
        ) <| ((request, body, conn) => {
          web_handle(
            shared,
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
      bridge_models(
        conn,
        shared,
        config,
        header_get(request.headers, "x-pi-moon-session"),
      ) catch {
        _ => ()
      }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "GET /models")
    return
  }
  if path == "/anthropic/v1/messages" {
    if verb == "POST" {
      let body_bytes = body.read_all().binary() catch { _ => b"" }
      bridge_messages(conn, shared, config, skills, request.headers, body_bytes) catch {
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
  // 页面删会话 = 解绑（owner 决策）：移出注册表 + 索引墓碑，内核文件保留。
  if path.has_prefix("/api/sessions/") {
    if verb == "DELETE" {
      let raw = path["/api/sessions/".length():].to_owned()
      match web_session_key(Some(raw)) {
        Some(id) => {
          let ok = web_unbind_entry(shared, id)
          if ok {
            web_json_ok(conn)
          } else {
            bridge_fail(conn, 409, "Conflict", "回合仍在进行，稍后再试")
          }
        }
        None => bridge_fail(conn, 400, "Bad Request", "invalid session id")
      }
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "DELETE /api/sessions/{id}")
    return
  }
  // 中断入口：带 x-pi-moon-session 定向中断该会话在跑的回合（#46 落地后页面
  // 「停止生成」走这里）；无头 = 中断全部在跑的条目（脚本兜底，与旧单 Agent
  // 语义对齐）。
  if verb == "POST" && path == "/api/abort" {
    match web_session_key(header_get(request.headers, "x-pi-moon-session")) {
      Some(id) => web_abort_entry(shared, id)
      None => web_abort_all(shared)
    }
    web_json_ok(conn)
    return
  }
  // 技能清单（阶段 2「+」菜单「插入技能」）：随启动时装载的清单下发，只读，
  // 不建条目。技能清单一轮启动内不变，但重启会重装 → no-store 防页面缓存。
  if path == "/api/skills" {
    if verb == "GET" {
      conn.send_response(200, "OK", extra_headers={
        "Content-Type": "application/json",
        "Cache-Control": "no-store",
      })
      conn.write_string(web_skills_json(skills))
      conn.end_response()
      return
    }
    bridge_fail(conn, 405, "Method Not Allowed", "GET /api/skills")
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
