// Web UI 服务端 —— 见 webui_html.mbt 头注释（协议总览）。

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
/// /events 推送的一帧：读共享队列，把 cursor 之后的新事件续传给连接。
///
/// 返回是否写出了内容（调用方据此决定发不发心跳）。cursor 用 Ref 传入：
/// 跨帧持有，帧内回写。base 与 events 必须在**同一个同步段**抓下
/// （R7-m4）：emit 是 async 的 —— 发送缓冲满时写 socket 会 yield，期间
/// 泵可以继续 `web_push`、甚至砍半换数组。cursor 回写必须用抓下的那份
/// base 配（旧）数组长度，才等于「最后一条已写事件的绝对序号 + 1」；
/// 若回写时现读 shared.base.val，砍半已把 base 推进 drop 格，算出的
/// cursor 比正确值大 drop，该连接随后漏掉最多 ~800 条事件。
///
/// `snapshot` 是惰性的全量状态 JSON（只在 resync 时才序列化，平时每帧
/// 调用零成本）。cursor 落进被砍区间时发它（obs-3）：被砍事件静默丢弃
/// 会让页面停在「生成中」或滞留旧会话（丢的若是 turn end / reset）——
/// 全量 snapshot 让页面整体重渲染，客户端零改动（复用已有的
/// snapshot 处理）；随后跳过整个积压（snapshot 已含此刻状态，重放反而
/// 会重复渲染），只续传未来的事件。
async fn web_sse_tick(
  shared : WebShared,
  cursor : @ref.Ref[Int],
  emit : async (String) -> Unit,
  snapshot : () -> String,
) -> Bool {
  let events = shared.events.val
  let base = shared.base.val
  // len 必须与 base 在同一同步段抓下（R8-m1）：resync 分支的 emit 是 async
  // 的（snapshot 一次可能超 4K 发送缓冲，对不读的 socket 会一直 yield 到
  // 可写），期间泵可以继续 web_push（原地追加变长 / 砍半换数组）。这些
  // 快照之后的事件不在 snapshot 里，回写时现读 events.length() 会把
  // cursor 一并越过它们 —— 下一帧永不补送。用快照时刻冻结的长度，cursor
  // 恰好落在「快照含到的最后一条」之后，下一帧从它们续传。
  let len = events.length()
  let start = cursor.val - base
  if start < 0 {
    // 队列砍前半会把 base 推进 drop 格：长期挂着的连接（cursor 落在
    // 砍掉的区间里）算出来的 start 是负数 —— 不拦住的话 events[负数]
    // 直接 panic 掀翻整个服务器（R6 探针实机抓到：流式回合每回合上千
    // 个 delta 事件，两轮就触发一次砍半）；只拦不跳也不行，cursor
    // 停在负数永远追不上，连接从此只收 ping（实机第二次抓到）。
    emit("data: " + snapshot() + "\n\n")
    cursor.val = base + len
    return true
  }
  if start < events.length() {
    let mut i = start
    while i < events.length() {
      emit("data: " + events[i] + "\n\n")
      i = i + 1
    }
    cursor.val = base + events.length()
    return true
  }
  false
}

///|
/// `ConversationReset` 归约完成后的 writer 换新（observer 回调里调）。
///
/// `pump` 是同步的：reduce → observer 之间没有 await，所以这里看到的 state 一定
/// 是新会话；在这个点把 `/api/new` 备好的 writer 换上，400ms 落盘器不可能夹在
/// 「state 已新、writer 还旧」或「writer 已新、state 还旧」的中间（R4 m-1）。
fn web_on_reset(shared : WebShared) -> Unit {
  // 换会话窗口关闭：窗口里的中断标志保持规则随之失效，之后的 UserMessage
  // 照旧清 abort（新会话的正常开工）。
  shared.switching.val = false
  match shared.pending.val {
    Some(pending) => {
      shared.writer.val = Some(pending.writer)
      shared.pending.val = None
    }
    None => ()
  }
  web_mark_dirty(shared)
}

///|
/// action 流 → SSE 事件 + 落盘脏标记 + 换会话窗口的中断标志维护。
///
/// UserMessage 上清 abort 是「新回合开工」：上一轮的中断标志不清掉，provider
/// 一进来就自我掩断。但换会话窗口（switching）里反过来：保持 abort，让窗口
/// 里归约的输入要么被在跑的 effect 在下一个检查点放弃、要么立即自掩 —— 窗口
/// 里的回合本来就该随旧会话一起被抛下（R6-M1 W3：先归约 user 再归约
/// AbortRequest 时，清了标志在跑的 effect 就读不到中断了）。抽成函数让测试
/// 与 run_webui 共享同一份行为。
fn web_install_observer(agent : @runtime.Agent, shared : WebShared) -> Unit {
  agent.observe(action => {
    match web_event(action, @sys.now()) {
      Some(json) => web_push(shared, json)
      None => ()
    }
    match action {
      @action.UserMessage(_) => {
        if shared.switching.val {
          shared.abort.val = true
        } else {
          shared.abort.val = false
        }
        web_mark_dirty(shared)
      }
      @action.ConversationReset(_) => web_on_reset(shared)
      @action.ToolResult(_)
      | @action.CompactDone(_)
      | @action.TurnEnd => web_mark_dirty(shared)
      _ => ()
    }
  })
}
///|
/// 有新内容要落盘：dirty 置真 + 代次推进（R5-M1c）。
///
/// persist 开始时记下代次，结束时只当代次没变才把 dirty 清掉 —— persist 途中
/// 到达的动作把代次推走了，落盘器下一轮会再 flush 一次把尾巴补进文件，不会被
/// 无条件的 `dirty=false` 吞掉。
fn web_mark_dirty(shared : WebShared) -> Unit {
  shared.dirty.val = true
  shared.dirty_gen.val = shared.dirty_gen.val + 1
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
  let _ = system_prompt
  let shared : WebShared = {
    abort,
    switching: @ref.Ref(false),
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
    dirty_gen: @ref.Ref(0),
    writer: @ref.Ref(writer0),
    pending: @ref.Ref(None),
    persist_lock: @async.Mutex(),
  }
  web_install_observer(agent, shared)
  // web_abort 要被 provider 闭包读到 —— 这里再包一层当前值同步已经完成
  // （abort 就是 main.mbt 传进来的同一个 Ref）。
  let _ = abort
  // 会话落盘器：400ms 轮询脏标记，替代 TUI 时代的每回合落盘。
  @async.with_task_group(group => {
  // 环驱动器：HTTP handler 只 enqueue，真正跑环在这里 —— agent.run() 内部
  // await 网络/进程时会yield，事件循环得以交替处理 SSE 与新请求。
  group.spawn_bg(async fn() {
    while true {
      web_pump_tick(agent, auto_compact=config.compaction.enabled)
    }
  })
    group.spawn_bg(async fn() {
      while true {
        @async.sleep(400)
        if shared.dirty.val {
          // 换会话窗口期（/api/new 已把 reset 入队、还没归约）：state 还是旧
          // 会话，shared.writer 也还是旧 writer（两者同在 reset 归约的那一刻
          // 才换新，且换新是无 yield 的原子段）—— 拿旧 writer flush 旧 state
          // 恰好把窗口里迟到的回合尾巴补进旧文件（R6-M1：abort 超时的卡死
          // effect 输出落在 reset 归约之前，旧文件不再缺尾巴）。「新 writer +
          // 旧 state」不存在；「中途 reset 归约」由 web_persist_locked 的
          // 回写守卫挡住（writer 已换则不回写、不注入 SessionPersisted）。
          shared.persist_lock.acquire()
          let gen0 = shared.dirty_gen.val
          web_persist_locked(shared, agent)
          shared.persist_lock.release()
          // persist 期间有新动作归约（代次被推走）：dirty 保持为真，下一轮补 flush。
          if shared.dirty_gen.val == gen0 {
            shared.dirty.val = false
          }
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
  body.read_all().text() catch {
    err => "JSON 解析失败：" + err.to_string()
  }
}

///|
/// `/api/send` 的入队决策（cba9e08 回归修复，R6-M2）。
///
/// - **空闲**：只入队不跑环，泵 ≤120ms 后归约（send() 会在 handler 上下文里
///   把整个新回合 await 到结束，HTTP 请求被卡到回合完）。
/// - **回合在跑**（phase ≠ Idle）：`reduce_inline` **同步归约** —— steer 进
///   `steer_queue` / followUp 进 `follow_up_queue`，由 `ToolBatchDone` /
///   `TurnEnd` 在**回合内**续投。cba9e08 改 enqueue 后，队列里的 QueueInput
///   要等泵从在跑的 effect 链回到外层循环才归约，那时回合已结束、相位已
///   Idle，steer 退化成回合后的普通新回合：UI 的「已排队（steer）」永不出现，
///   `steer:` 标签 / `queued` meta 丢失。reduce_inline 不碰队列、不跑环，
///   正是 SessionPersisted 那批原语的适用场景。
fn web_queue_input(
  agent : @runtime.Agent,
  text : String,
  queue_kind : @common.QueueKind?,
) -> Unit {
  match queue_kind {
    Some(kind) =>
      if agent.state.phase == @common.Idle {
        agent.enqueue(@action.QueueInput({ text, content: [], kind, }))
      } else {
        agent.reduce_inline(@action.QueueInput({ text, content: [], kind, })) catch {
          _ => ()
        }
      }
    None =>
      if agent.state.phase == @common.Idle {
        agent.enqueue(@action.UserMessage({ text, content: [], }))
      } else {
        agent.reduce_inline(
          @action.QueueInput({ text, content: [], kind: @common.Steer, }),
        ) catch {
          _ => ()
        }
      }
  }
}

///|
/// 环驱动器的一圈：有活跑环，跑完判一次自动压缩。
///
/// `agent.run()` 返回 = 队列空 + effect 空 = 环彻底停下来 —— 与 CLI 的
/// `agent.send()` 返回同一时机，是唯一安全的压缩发起点（压缩要整份换掉
/// messages）。以前 Web UI 长会话只能手敲 `/compact`（R6-m2）；压缩在泵
/// 上下文里跑，压完 CompactDone 走 observer 照常落盘 + SSE。单独拎成函数
/// 是让测试能复刻同一驱动形状。
async fn web_pump_tick(agent : @runtime.Agent, auto_compact~ : Bool) -> Unit {
  if agent.pending() {
    agent.run()
    maybe_auto_compact(agent, auto_compact)
  } else {
    @async.sleep(120)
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
  request : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit raise {
  let path = request.path
  let method = match request.meth {
    @http.Get => "GET"
    _ => "POST"
  }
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
    let cursor : @ref.Ref[Int] = @ref.Ref(
      shared.base.val + shared.events.val.length(),
    )
    // 心跳 + 事件推送；断连时写不出去就收工（页面会自己重连）。
    let alive = true
    let mut ticks = 0
    while alive {
      @async.sleep(150)
      let wrote = web_sse_tick(
        shared,
        cursor,
        async fn(line) {
          conn.write_string(line)
        },
        fn() {
          web_snapshot(agent.state)
        },
      )
      if wrote {
        conn.flush()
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
      // 侧栏列 sessions 目录里当前 cwd 的会话清单。
      Some(paths) => {
        let dir = match paths.file.rev_find("/") {
          Some(index) => paths.file[:index].to_owned()
          None => "."
        }
        web_session_list(dir)
      }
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
    web_queue_input(agent, expanded, queue_kind)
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
      Some(_) => {
        let new_paths = web_new_session(shared, agent, config.agent_dir, cwd)
        web_json_msg(conn, "{\"ok\":true,\"id\":" + web_q(new_paths.id) + "}")
      }
    }
    return
  }
  conn.send_response(404, "Not Found")
  conn.end_response()
}

///|
/// 「＋ 新会话」的服务端半边：旧会话先落盘，再开**新文件**。
///
/// 文件身份就是会话身份 —— **只有一个 id**：`new_session_paths` 生成的
/// `paths.id` 同时用于文件名、header、`ConversationReset.session_id` 和浏览器
/// 响应；任何一处另生成一个 id 都会让「文件名 id ≠ header id」，按响应 id
/// 恢复就 NotFound（R4 M-1）。
///
/// 并发纪律（R5-M1）
/// - **全程持 `persist_lock`**：旧会话的收尾 flush 与 400ms 落盘器、其他 handler
///   串行化，不会拿同一个未推进的 writer 写两遍（重复 header / 重复消息）
///   （R5-M1a）；
/// - **待切换的新会话只挂一个，后来者合并**：已挂起时直接返回同一个 id，
///   不再建第二个会话 —— 并发 / 连点不会产生「ok 但没有文件」的响应 id
///   （R5-M1b，单槽被后到覆盖的问题）；
/// - **回合在跑先中止**：点「新会话」就是抛下当前回合；不等它收尾的话，
///   剩余的回合输出会在收尾 persist 之后、reset 归约之前落到旧 state 上，
///   被 reset 抹掉且没落盘（真机探针实测丢 6/10）；
/// - **旧会话的尾巴先归约完、再落盘、最后才入队 reset**：先把已入队的动作等
///   泵归约完（只等归约，不等在跑的 effect），再 persist 到「一次 flush 期间
///   没有任何新动作归约」为止，然后才入队 reset —— 之后到达的消息 FIFO 排在
///   reset 后面，全部归新会话；persist 期间到达的消息已被 flush 进旧文件，
///   旧文件不丢尾巴（R5-M1c，代次校验）。
async fn web_new_session(
  shared : WebShared,
  agent : @runtime.Agent,
  agent_dir : String,
  cwd : String,
  spin_budget~ : Int = 6000,
) -> @session.SessionPaths {
  shared.persist_lock.acquire()
  // 已有待切换的新会话（上一次点击还没归约）：合并 —— 返回同一个待切换 id。
  match shared.pending.val {
    Some(pending) => {
      shared.persist_lock.release()
      return pending.paths
    }
    None => ()
  }
  // 新文件先建好、header 先写（R6-M1，W4 窗口）：init_file 是 async IO，
  // 放在收尾 flush 循环之后的话，「flush 成功 → enqueue(reset)」之间就有
  // await —— 窗口里到达并被泵归约的 user 排在 reset 前面、却不在最后一次
  // flush 里，两个文件都没有（单元 W4：30 次 26 丢）。提前建好之后，这一段
  // 不再有任何 await。
  let new_paths = @session.new_session_paths(agent_dir, cwd, @sys.now())
  let new_writer = @session.SessionWriter::new(new_paths.file, new_paths.id)
  // header 立即落盘：响应 id 从这一刻起就有对应文件（R5-M1b）。写失败不拦
  // 新会话：writer 保持未写状态，之后第一次 flush 会补 header。
  let new_writer = new_writer.init_file(cwd) catch { _ => new_writer }
  // 回合在跑（队列非空 / deferred 非空 / **effect 在跑**）：先请求中止 ——
  // 点「新会话」的语义就是抛下当前回合。旧门只看 pending()，而 flush_deferred
  // 先 remove(0) 再 await，effect 在跑期间 pending() 恒为 false —— 流式中点
  // 新会话根本不发 AbortRequest，回答归约到旧 state 后被 reset 抹掉、落盘器
  // 又因 pending 跳过，旧文件永远缺这条回答（R6-M1 真机 50/300/1500ms 三档
  // 22/22 丢）。有界等待 effect 收尾（abort 后 provider 流在下一个检查点
  // 退出），超时则继续 —— 不让一个卡死的请求永远挡住换会话。
  if agent.pending() || agent.busy() {
    shared.switching.val = true
    shared.abort.val = true
    agent.enqueue(@action.AbortRequest)
    let mut waited = 0
    while (agent.pending() || agent.busy()) && waited < 500 {
      @async.sleep(10)
      waited = waited + 1
    }
    if !(agent.pending() || agent.busy()) {
      // 已安静：abort 可以清（窗口期里新到的输入由 switching 让 observer
      // 保持中断标志，不用这里管；reset 归约时窗口关闭）。
      shared.abort.val = false
    }
    // 超时仍忙：留着 abort=true 与 switching=true，让在跑的 effect 在下一个
    // 检查点停；此刻 400ms 落盘器正阻塞在本函数持有的 persist_lock 上，迟到的
    // 输出由下面的收尾循环自己 persist 补进旧文件。
  }
  // 先等已入队的动作归约完，再 persist；循环到「一次 flush 期间没有任何新
  // 动作归约、队列也空、也没有在跑的 effect」为止。期间到达的消息全部进旧
  // 文件（代次校验，R5-M1c）。busy 是 R6-M1 补的退出条件：在跑 effect 迟到的
  // llm.done / turn.end 不等它落地就 enqueue reset 的话，那些输出会落到新
  // state 上（泄漏进新会话；本函数持锁期间落盘器进不来，只有这里的 persist
  // 能写文件）。等待必须真 yield（sleep）。
  // 有界（R7-m1）：里外两层共用同一份 tick 预算（spin_budget × 2ms，默认
  // 6000 ≈ ~12s）。只给外层计数的旧写法在 provider 无视 abort 时是无界的 ——
  // AbortRequest 自己排在队列里，泵卡在在跑的 effect 里不归约它，内层的
  // 「等队列清空」永不完（探针实测 45s）。预算耗尽就继续收尾：reset 之后被
  // 抱下的 effect 输出落在新会话之前先归约到旧 state，reset 一起被抱弃；
  // 新 state 侧由相位/节点守卫丢弃，不泄漏。代价：预算耗尽后 effect 才送出的
  // 回答若未赶上任何一次 persist，就不进旧文件（旧文件留悬置回合）—— 与
  // 崩溃中断的形状同口径，是「有界等待换会话」的明码标价。
  let mut tail_ticks = 0
  while tail_ticks <= spin_budget {
    while agent.queued() > 0 && tail_ticks <= spin_budget {
      @async.sleep(2)
      tail_ticks = tail_ticks + 1
    }
    // 清队纳入稳定判定（R9-m1）：还没投递的排队输入（回合中排队 steer/
    // followUp + 中断）先落成 Aborted 轨迹节点（全文进 detail，R8-m3），随
    // 本轮 persist 进旧文件。若这次 flush 的 IO 窗口里又有输入到达或输出归约
    // （dirty_gen 被推走 / queued>0 / 队列非空 / effect 在跑），稳定判定不过，
    // 循环再来一轮 —— 修前收尾 persist 在稳定判定**之后**，回来不复查，窗口
    // 里的输入不在刚才那份 flush 里、又随 reset 整体蒸发（旧/新都没有）。
    if !agent.state.steer_queue.is_empty() || !agent.state.follow_up_queue.is_empty() {
      agent.reduce_inline(@action.QueueClear) catch { _ => () }
    }
    let gen_before = shared.dirty_gen.val
    web_persist_locked(shared, agent)
    if shared.dirty_gen.val == gen_before &&
      agent.queued() == 0 &&
      !agent.busy() &&
      agent.state.steer_queue.is_empty() &&
      agent.state.follow_up_queue.is_empty() {
      break
    }
    tail_ticks = tail_ticks + 1
    @async.sleep(2)
  }
  // 退化收尾：稳定 break 时两条队列必空，走到这里只剩预算耗尽（R7-m1 的
  // 明码标价）—— 尽力清队留痕 + persist，不蒸发（R8-m3）。
  if !agent.state.steer_queue.is_empty() || !agent.state.follow_up_queue.is_empty() {
    agent.reduce_inline(@action.QueueClear) catch { _ => () }
    web_persist_locked(shared, agent)
  }
  // —— 从这里到 enqueue 是无 yield 的原子段 ——
  // 已入队的动作都已归约且都在旧文件里；reset 入队就是队列最后一条。
  agent.enqueue(
    @action.ConversationReset({
      session_id: Some(new_paths.id),
      session_path: Some(new_paths.file),
    }),
  )
  shared.pending.val = Some({ paths: new_paths, writer: new_writer })
  shared.dirty.val = false
  shared.persist_lock.release()
  new_paths
}

///|
/// 持有 `persist_lock` 期间调用：取当前 writer → flush → 仍是同一文件才回写。
///
/// 互斥是 R5-M1a 的核心：落盘器与 `/api/new` 都走这里，flush 在文件 IO 上
/// yield 时另一方拿不到锁，不可能拿同一个未推进的 writer 写两遍。
///
/// `SessionPersisted` 用 `reduce_inline` 同步归约（它只推进 persisted_seq）：
/// 不走 `agent.send()` —— 那会把整个环跑起来，队列里正好排着一条未归约的
/// user 输入时，连整个 LLM 回合都会在锁内被带起来，`/api/new` 会被卡到回合
/// 结束。
async fn web_persist_locked(
  shared : WebShared,
  agent : @runtime.Agent,
) -> Unit {
  match shared.writer.val {
    None => ()
    Some(taken) => {
      let (next, cursor) = taken.flush(agent.state) catch {
        err => {
          eprintln("[session] " + err.to_string())
          return
        }
      }
      // 回写守卫：flush 有 await，回来时 writer 可能已被 observer 换成新会话
      // 的 —— 只回写还是同一文件的那个（旧 writer 的推进版）。SessionPersisted
      // 也只在仍是同一会话时注入：reset 中途归约的话，旧 cursor 注到新 state
      // 上会把新会话的 persisted_seq 顶高，新会话开头的记录会被跳过。
      let still_current = match shared.writer.val {
        Some(current) => current.file == taken.file
        None => false
      }
      if still_current {
        shared.writer.val = Some(next)
        agent.reduce_inline(@action.SessionPersisted(cursor)) catch {
          _ => ()
        }
      }
    }
  }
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
