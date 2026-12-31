// POST /anthropic/v1/messages —— 桥的主路径。
//
// 请求 → 绑定条目（x-pi-moon-session，webpage_session.mbt）→ 提取最后一条 user 输入
// （附件还原）→ 认领 / 投递给条目的 Agent → 从条目的事件日志里逐条取出 action
// 翻成 Anthropic SSE 写回连接 → TurnEnd 收尾。
//
// 连接只是日志读者：断开（页面停止 / 刷新 / 断网）只让读者走人，回合照跑、
// 照常落盘，不触发任何中断（#46 的边界，见 README）。
//
// 事件映射（内核 action → Anthropic 流）：
//   TurnStart            → message_start（model=本轮生效模型：头切换成功则为切换后的）+ content_block_start(thinking)
//   LlmThinking(delta)   → content_block_delta(thinking_delta)
//   LlmStarted           → （正文块开始）content_block_start(text) + thinking 块关闭
//   LlmDelta(text)       → content_block_delta(text_delta)
//   ToolStart            → content_block_start(pi_tool)：name / args 摘要，status=wip
//   ToolProgress         → content_block_delta(pi_tool_delta)：status=wip + 输出摘录
//   ToolResult           → content_block_delta(pi_tool_delta)：status=ok|error + 结果摘录
//                          + content_block_stop（工具卡片块独立于正文，不再拼正文文本行）
//   LlmDone              → （一段结束的收口，见 stream_one）
//   LlmFailed/Giveup     → error 帧 + message_stop（页面按错误提示处理）
//   TurnEnd              → message_delta(stop_reason=end_turn) + message_stop

///|
/// 一条 /messages 请求的会话桥：SSE 写回 + 事件翻译。
struct Bridge {
  conn : @http.ServerConnection
  /// 本请求绑定的条目（x-pi-moon-session）。
  entry : KernelSession
  /// 本读者的绝对游标（entry.base + events 下标）。
  cursor : @ref.Ref[Int]
  /// SSE 序列号：content block 的临时 index。
  mut block_index : Int
  /// thinking 块是否已开。
  mut thinking_open : Bool
  /// 正文块是否已开。
  mut text_open : Bool
  /// 工具卡片块是否已开。
  mut tool_open : Bool
  /// 当前工具卡片对应的 tool_call_id：进度 / 结果按它认领，别的调用的不串卡。
  mut tool_call_id : String
  /// 出错收尾时给页面的错误文案。
  mut error_text : String?
}

///|
/// 工具卡片里参数原文的摘录上限（字符数）。
let pi_tool_args_limit : Int = 500

///|
/// 工具卡片里进度 / 结果摘录的上限（字符数）。
let pi_tool_text_limit : Int = 2000

///|
/// 按上限截断摘录；超长加省略号。
fn pi_tool_excerpt(text : String, limit : Int) -> String {
  if text.length() > limit {
    text[:limit].to_owned() + "…"
  } else {
    text
  }
}

///|
/// 工具卡片块的 content_block_start 载荷（原子下发 name / args，status=wip）。
fn bridge_tool_start_json(index : Int, name : String, args : String) -> String {
  "{\"type\":\"content_block_start\",\"index\":" +
  index.to_string() +
  ",\"content_block\":{\"type\":\"pi_tool\",\"name\":" +
  bridge_q(name) +
  ",\"args\":" +
  bridge_q(args) +
  ",\"status\":\"wip\",\"text\":\"\"}}"
}

///|
/// 工具卡片的 content_block_delta 载荷：text 是「到目前为止的全部摘录」（整段替换，
/// 不是增量），status 是 wip / ok / error。
fn bridge_tool_delta_json(index : Int, status : String, text : String) -> String {
  "{\"type\":\"content_block_delta\",\"index\":" +
  index.to_string() +
  ",\"delta\":{\"type\":\"pi_tool_delta\",\"status\":" +
  bridge_q(status) +
  ",\"text\":" +
  bridge_q(text) +
  "}}"
}

///|
/// 写一帧 SSE 并 flush。
async fn bridge_send(self : Bridge, event_type : String, json : String) -> Unit raise {
  self.conn.write_string(bridge_frame(event_type, json))
  self.conn.flush()
}

///|
/// 开一个 thinking 块（index 自增）。
async fn bridge_open_thinking(self : Bridge) -> Unit raise {
  if self.thinking_open {
    return
  }
  // 工具卡片开着先关掉（块按 index 顺序开闭，不叠着开）。
  bridge_close_tool(self)
  self.block_index = self.block_index + 1
  self.thinking_open = true
  bridge_send(
    self,
    "content_block_start",
    "{\"type\":\"content_block_start\",\"index\":" +
    self.block_index.to_string() +
    ",\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
  )
}

///|
/// 关 thinking 块。
async fn bridge_close_thinking(self : Bridge) -> Unit raise {
  if !self.thinking_open {
    return
  }
  self.thinking_open = false
  bridge_send(
    self,
    "content_block_stop",
    "{\"type\":\"content_block_stop\",\"index\":" + self.block_index.to_string() + "}",
  )
}

///|
/// 开一个正文块。
async fn bridge_open_text(self : Bridge) -> Unit raise {
  if self.text_open {
    return
  }
  // thinking 开着先关掉（Anthropic 顺序：thinking → text）。
  bridge_close_thinking(self)
  bridge_close_tool(self)
  self.block_index = self.block_index + 1
  self.text_open = true
  bridge_send(
    self,
    "content_block_start",
    "{\"type\":\"content_block_start\",\"index\":" +
    self.block_index.to_string() +
    ",\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
  )
}

///|
/// 关正文块。
async fn bridge_close_text(self : Bridge) -> Unit raise {
  if !self.text_open {
    return
  }
  self.text_open = false
  bridge_send(
    self,
    "content_block_stop",
    "{\"type\":\"content_block_stop\",\"index\":" + self.block_index.to_string() + "}",
  )
}

///|
/// 正文增量。
async fn bridge_text_delta(self : Bridge, text : String) -> Unit raise {
  bridge_open_text(self)
  bridge_send(
    self,
    "content_block_delta",
    "{\"type\":\"content_block_delta\",\"index\":" +
    self.block_index.to_string() +
    ",\"delta\":{\"type\":\"text_delta\",\"text\":" +
    bridge_q(text) +
    "}}",
  )
}

///|
/// 关工具卡片块。
async fn bridge_close_tool(self : Bridge) -> Unit raise {
  if !self.tool_open {
    return
  }
  self.tool_open = false
  self.tool_call_id = ""
  bridge_send(
    self,
    "content_block_stop",
    "{\"type\":\"content_block_stop\",\"index\":" + self.block_index.to_string() + "}",
  )
}

///|
/// 开一个工具卡片块（status=wip）：先收掉 thinking / 正文块，工具卡片独立成块，
/// 不再往正文里拼工具文本行。
async fn bridge_open_tool(self : Bridge, call : @message.ToolCall) -> Unit raise {
  bridge_close_thinking(self)
  bridge_close_text(self)
  bridge_close_tool(self)
  self.block_index = self.block_index + 1
  self.tool_open = true
  self.tool_call_id = call.id
  bridge_send(
    self,
    "content_block_start",
    bridge_tool_start_json(
      self.block_index,
      call.name,
      pi_tool_excerpt(call.arguments, pi_tool_args_limit),
    ),
  )
}

///|
/// 把一条 action 翻成 SSE；返回 true 表示流已收尾（TurnEnd）。
async fn bridge_action(self : Bridge, action : @action.AgentAction) -> Bool raise {
  match action {
    @action.TurnStart => false
    @action.LlmThinking(fragment) => {
      bridge_open_thinking(self)
      bridge_send(
        self,
        "content_block_delta",
        "{\"type\":\"content_block_delta\",\"index\":" +
        self.block_index.to_string() +
        ",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":" +
        bridge_q(fragment) +
        "}}",
      )
      false
    }
    @action.LlmDelta(fragment) => {
      bridge_text_delta(self, fragment)
      false
    }
    @action.ToolStart(call) => {
      bridge_open_tool(self, call)
      false
    }
    @action.ToolProgress(data) => {
      // 只更新本卡片对应的调用；没开卡（工具不存在或已被收掉）静默忽略。
      if self.tool_open && data.tool_call_id == self.tool_call_id {
        let text = @message.contents_text(data.content)
        if !text.is_empty() {
          bridge_send(
            self,
            "content_block_delta",
            bridge_tool_delta_json(
              self.block_index,
              "wip",
              pi_tool_excerpt(text, pi_tool_text_limit),
            ),
          )
        }
      }
      false
    }
    @action.ToolResult(result) => {
      // 没有对应 ToolStart 的结果（中断时剩余调用被补失败结果）也补一张卡片。
      if !(self.tool_open && result.tool_call_id == self.tool_call_id) {
        bridge_open_tool(self, {
          id: result.tool_call_id,
          name: result.tool_name,
          arguments: "",
        })
      }
      bridge_send(
        self,
        "content_block_delta",
        bridge_tool_delta_json(
          self.block_index,
          if result.is_error {
            "error"
          } else {
            "ok"
          },
          pi_tool_excerpt(@message.contents_text(result.content), pi_tool_text_limit),
        ),
      )
      bridge_close_tool(self)
      false
    }
    @action.LlmFailed(data) => {
      self.error_text = Some(data.error)
      false
    }
    @action.LlmGiveup(data) => {
      self.error_text = Some(data.error)
      false
    }
    @action.TurnEnd => {
      // thinking / 正文 / 工具卡片块在这里统一收口。
      bridge_close_tool(self)
      bridge_close_thinking(self)
      bridge_close_text(self)
      true
    }
    _ => false
  }
}

///|
/// POST /anthropic/v1/messages 的完整处理：读 body → 解析 → 绑定条目 → 投内核
/// → SSE 回写。
async fn bridge_messages(
  conn : @http.ServerConnection,
  shared : WebShared,
  config : @provider.PiConfig,
  skills : Array[@context.Skill],
  headers : Map[@http.CaseInsensitiveString, String],
  body : Bytes,
) -> Unit raise {
  // ── 解析请求体 ──
  let parsed = @json.parse(@utf8.decode_lossy(body)) catch {
    _ => {
      bridge_fail(conn, 400, "Bad Request", "request body is not valid JSON")
      return
    }
  }
  let fields = match parsed {
    Object(fields) => fields
    _ => {
      bridge_fail(conn, 400, "Bad Request", "request body must be a JSON object")
      return
    }
  }
  let messages = match fields.get("messages") {
    Some(Array(items)) => items
    _ => {
      bridge_fail(conn, 400, "Bad Request", "request has no messages")
      return
    }
  }
  // 最后一条 user 输入：content 是 string 或块数组。倒序找，找到即停。
  let mut input_text = ""
  let input_content : Array[@message.Content] = []
  let mut found = false
  let total = messages.length()
  let mut i = total - 1
  while i >= 0 {
    match messages[i] {
      Object(item) =>
        match item.get("role") {
          Some(String("user")) => {
            found = true
            match item.get("content") {
              Some(String(text)) => input_text = text
              Some(Array(blocks)) => {
                let texts : Array[String] = []
                for block in blocks {
                  match block {
                    Object(b) =>
                      match b.get("type") {
                        Some(String("text")) =>
                          match b.get("text") {
                            Some(String(text)) => texts.push(text)
                            _ => ()
                          }
                        Some(String("image")) | Some(String("document")) =>
                          // file_id 引用 → 还原成 data URL / 文本
                          match b.get("source") {
                            Some(Object(src)) =>
                              match src.get("file_id") {
                                Some(String(file_id)) =>
                                  match file_store.files.val.get(file_id) {
                                    Some(file) => {
                                      let (blocks2, note) = web_file_blocks(file)
                                      for block2 in blocks2 {
                                        input_content.push(block2)
                                      }
                                      if !note.is_empty() {
                                        texts.push(note)
                                      }
                                    }
                                    None => texts.push("[附件已失效，请重新上传：" + file_id + "]")
                                  }
                                _ => ()
                              }
                            _ => ()
                          }
                        _ => ()
                      }
                    _ => ()
                  }
                }
                if texts.length() > 0 {
                  input_text = texts.join("\n\n")
                }
              }
              _ => ()
            }
            i = -1 // break
          }
          _ => i = i - 1
        }
      _ => i = i - 1
    }
  }
  if !found {
    bridge_fail(conn, 400, "Bad Request", "request has no user message")
    return
  }
  // 空输入（没有文本也没有附件块）同样当"没有 user 消息"：直接 400。
  // 必须挡在认领之前 —— 认领后无人投递会把条目永久楔死在 running
  // （消息排队到超时、不可淘汰、解绑 409，评审 F2）。
  if web_user_input_empty(input_text, input_content) {
    bridge_fail(conn, 400, "Bad Request", "request has no user message")
    return
  }
  // ── 绑定：x-pi-moon-session = 页面会话 id（issue #38；首现新建即 #37）──
  let entry = match web_entry_for(shared, web_session_key(header_get(headers, "x-pi-moon-session"))) {
    Some(entry) => entry
    None => {
      bridge_fail(conn, 503, "Service Unavailable", "内核会话数已达上限（都有回合在跑），请稍后重试")
      return
    }
  }
  // ── 认领（同步；紧跟绑定，任何挂起点之前，防淘汰）+ 读者登记 ──
  // 游标 = 登记时的绝对队尾：本请求只翻译之后归约的 action。
  let claimed = web_turn_claim(entry)
  let cursor = @ref.Ref(entry.base.val + entry.events.val.length())
  let reader_id = web_reader_add(entry, cursor)
  // 登记之后的每条退出路径（正常收尾 / 任何写失败抛出——send_response、
  // message_start、consume 里的写帧）都必须摘读者，否则留僵尸读者：
  // 裁剪游标永久卡死、日志无界（评审 F3）。defer 在成功与抛错两路都执行；
  // release 按 id 过滤，幂等。
  // 认领到投递之间没有抛点（头处理同步、expand_skill_input 自吞错、
  // enqueue/spawn 同步），认领出的 running 在 spawn 后归驱动任务所有，
  // 这里无需额外复位。
  defer web_reader_release(entry, reader_id)
  // ── 请求头：模型 / provider / 思考 / 搜索（读本条目 Agent 的 state；不得引入挂起点）──
  let agent = entry.agent
  let model_header = header_get(headers, "x-pi-moon-model")
  let provider_header = header_get(headers, "x-pi-moon-provider")
  let thinking_header = header_get(headers, "x-pi-moon-thinking")
  let search_header = header_get(headers, "x-pi-moon-search")
  // 页面旧版恒发占位 id：头值在内核清单里才切，否则保持当前模型；空值 = 页面未选，
  // 跟随服务端默认。message_start 要回本轮生效的模型：enqueue 不会立刻归约，
  // 不能等去读 agent.state。
  // 思考档位按**切换后的目标模型**校验（清单条目公布 reasoning/thinking_levels）；
  // 没切模型就是当前模型。
  let mut target_provider = agent.state.provider_name
  let mut effective_model = agent.state.model_id
  if model_header is Some(model) {
    match
      bridge_model_spec(
        config,
        agent.state.provider_name,
        agent.state.model_id,
        agent.state.thinking_level,
        model,
        provider_header,
      ) {
      Some(spec) => {
        target_provider = spec.provider
        effective_model = spec.model_id
        agent.enqueue(@action.ModelChanged(spec))
      }
      None => ()
    }
  }
  if thinking_header is Some(flag) {
    let levels = web_thinking_levels_of(config, target_provider, effective_model)
    match web_thinking_level(flag, levels) {
      Some(level) => {
        if level != agent.state.thinking_level {
          agent.enqueue(@action.ThinkingChanged(level))
        }
      }
      None => () // web_thinking_level 已打忽略日志；保持当前档位
    }
  }
  if search_header is Some(_) {
    // 搜索开关桥到工具集：MVP 先忽略（内核默认工具集已含可用工具）。
  }
  // ── 投给内核 ──
  let expanded = expand_skill_input(input_text, skills) catch { _ => input_text }
  // 空输入在上面已经 400 拦下：这里必然有可投递的内容。
  // 附件块 + 文本合成 UserInput。
  let content = if input_text.is_empty() {
    input_content
  } else {
    let copy : Array[@message.Content] = []
    for block in input_content {
      copy.push(block)
    }
    copy.push(@message.Text(expanded))
    copy
  }
  let content2 = if content.length() == 0 {
    [@message.Text(expanded)]
  } else {
    content
  }
  // 重新取着投：expand_skill_input 的挂起点期间条目的 Agent 可能已被预算回收
  // 换新，web_dispatch_claimed 内部会重新读 entry.agent。三个决定各用各的判据
  // （判据的推导见 webpage_session.mbt 的 web_dispatch_claimed）。
  let queued = web_dispatch_claimed(shared, entry, claimed, expanded, content2)
  // ── SSE 响应头 ──
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "text/event-stream",
    "Cache-Control": "no-cache",
    "Connection": "keep-alive",
    "X-Accel-Buffering": "no",
  })
  let bridge : Bridge = {
    conn,
    entry,
    cursor,
    block_index: -1,
    thinking_open: false,
    text_open: false,
    tool_open: false,
    tool_call_id: "",
    error_text: None,
  }
  // message_start：本条目的内核会话 id + 当前（可能已被头切换）模型。
  bridge_send(
    bridge,
    "message_start",
    "{\"type\":\"message_start\",\"message\":{\"id\":\"" +
    entry.agent.state.session_id +
    "\",\"model\":" +
    bridge_q(effective_model) +
    ",\"usage\":{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":0}}}",
  )
  // 消费事件日志：这里逐条取出翻成 Anthropic SSE 写回连接，直到自己这回合的
  // TurnEnd。连接断了写帧会抛错：defer 摘读者，回合照跑、照常落盘，不中断。
  try {
    bridge_consume(bridge, queued)
  } catch {
    _ => ()
  }
}

///|
/// 排队流：上一回合的 TurnEnd 之后，followUp 是否真的开跑了。
/// TurnEnd 迁移在同一归约里把 followUp 投进新回合（相位同步置 Thinking），
/// 所以看相位就够；新回合已经整个跑完的极端情形看日志里随后的 LlmStarted。
/// `after` 是 TurnEnd 之后的绝对游标（裁剪只丢所有读者已读的前缀，
/// 本读者还没读到那里，之后的事件一定还在）。
fn web_followup_started(entry : KernelSession, after : Int) -> Bool {
  if entry.agent.state.phase != @common.Idle {
    return true
  }
  let last = entry.base.val + entry.events.val.length()
  let mut i = after
  while i < last {
    if entry.events.val[i - entry.base.val] is @action.LlmStarted {
      return true
    }
    i = i + 1
  }
  false
}

///|
/// 桥的 action 消费循环：等自己这回合的 TurnEnd 收尾。
///
/// 非排队流：从登记游标起逐条翻译，直到 TurnEnd。
/// 排队流（queued=true）：先跳过上一回合的剩余事件（含它的 TurnEnd），等新回合
/// 的第一个事件出现再翻译，直到新回合的 TurnEnd。三道保险：
///   ① 绝对上限 WEB_FOLLOWUP_WAIT_MS：超时给 error 帧并收尾（排队的消息留在
///      内核队列里，上一回合结束后仍会被执行并落盘，不撤回）；
///   ② 丢失检测：TurnEnd 后短窗口内没等到新回合的第一个事件（followUp 没投 ——
///      上一回合被中断时内核不投队列）→ error 帧请用户重发；
///   ③ ~2 分钟没有任何 action：极长工具执行也该有进度；超时按错误收流（现有语义）。
async fn bridge_consume(self : Bridge, queued : Bool) -> Unit raise {
  let entry = self.entry
  let started = @sys.now()
  let mut skipping = queued
  let mut ticks = 0
  let mut done = false
  while !done {
    @async.sleep(60)
    let last_abs = entry.base.val + entry.events.val.length()
    if self.cursor.val < last_abs {
      let mut progressed = false
      while self.cursor.val < last_abs && !done {
        // 索引必须现读 entry.base：bridge_action 写 socket 是挂起点，挂起期间
        // janitor 可能裁剪日志（base 前移、events 换新数组），用旧快照算下标
        // 会越界。裁剪只丢所有读者已读的前缀，本读者的 cursor 永远 ≥ base，
        // cursor - base 现算恒合法。
        let action = entry.events.val[self.cursor.val - entry.base.val]
        self.cursor.val = self.cursor.val + 1
        progressed = true
        if skipping {
          if action is @action.TurnEnd {
            // 上一回合收尾。followUp 若被投递，新回合的事件会在同一批归约里
            // 紧随其后；等不到 = 上一回合被中断、队列没投。
            skipping = false
            if !web_followup_started(entry, self.cursor.val) {
              self.error_text = Some("上一回合被中断，本条消息未处理，请重发")
              done = true
            }
          }
          continue
        }
        // 写失败（连接断了）直接上抛：外层 catch 摘读者，回合照跑、照常落盘。
        // 不在这里吞错 —— 吞了读者就永远不释放，日志也永远清不掉。
        done = bridge_action(self, action)
      }
      if progressed {
        ticks = 0
      }
    } else {
      ticks = ticks + 1
      // ~2 分钟没有任何 action：极长工具执行也该有进度；超时说明环死了，
      // 按错误收流，页面能恢复输入。回合照跑（可能在跑极长的工具，页面已放弃）。
      if ticks > 2000 {
        self.error_text = Some("服务器长时间没有进展，连接已收尾。请重试。")
        done = true
      }
    }
    // 排队等待是绝对时限：不论上一回合是否还在出字。
    if skipping && @sys.now() - started > WEB_FOLLOWUP_WAIT_MS.to_int64() {
      self.error_text = Some("上一回合仍在后台生成，本条消息已排队、稍后会被处理")
      done = true
    }
  }
  web_finish_stream(self)
}

///|
/// 收尾帧：error（若有）→ message_delta(end_turn) → message_stop → 结束响应。
async fn web_finish_stream(self : Bridge) -> Unit raise {
  match self.error_text {
    Some(error) => {
      bridge_close_tool(self)
      bridge_close_thinking(self)
      bridge_close_text(self)
      bridge_send(
        self,
        "error",
        bridge_error_body(error),
      )
    }
    None => ()
  }
  bridge_send(
    self,
    "message_delta",
    "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":0}}",
  )
  bridge_send(self, "message_stop", "{\"type\":\"message_stop\"}")
  self.conn.end_response()
}

///|
/// `x-pi-moon-thinking` 头的值 → 档位名；None 表示忽略该头、保持当前档位。
///
/// trim + 小写后命中 levels → 该档；老页面兼容："true"→high、"false"/"off"→off
/// （仅当目标档位确实在 levels 里）。其余一律 None + 一行 stderr 忽略日志
/// （不 400：回复照常，保持当前档位）。
async fn web_thinking_level(header : String, levels : Array[String]) -> String? {
  let wanted = header.trim(chars=" \t").to_owned().to_lower()
  // 空值 = 页面未选（发空头）：保持服务端默认，静默不记日志。
  if wanted.is_empty() {
    return None
  }
  if levels.contains(wanted) {
    return Some(wanted)
  }
  match wanted {
    "true" => if levels.contains("high") {
      return Some("high")
    }
    "false" | "off" => if levels.contains("off") {
      return Some("off")
    }
    _ => ()
  }
  eprintln(
    "[pi-moon] 忽略 x-pi-moon-thinking=\{wanted}：不在目标模型的思考档位里，保持当前档位",
  )
  None
}

///|
/// header 取值（大小写不敏感）。
fn header_get(headers : Map[@http.CaseInsensitiveString, String], name : String) -> String? {
  for entry in headers {
    if entry.0.to_string().to_lower() == name.to_lower() {
      return Some(entry.1)
    }
  }
  None
}
