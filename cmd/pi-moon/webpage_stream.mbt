// POST /anthropic/v1/messages —— 桥的主路径。
//
// 请求 → 提取最后一条 user 输入（附件还原）→ 投给内核 agent →
// observe 的 action 流实时翻成 Anthropic SSE 事件写回连接 → TurnEnd 收尾。
//
// 事件映射（内核 action → Anthropic 流）：
//   TurnStart            → message_start（model=内核当前模型）+ content_block_start(thinking)
//   LlmThinking(delta)   → content_block_delta(thinking_delta)
//   LlmStarted           → （正文块开始）content_block_start(text) + thinking 块关闭
//   LlmDelta(text)       → content_block_delta(text_delta)
//   ToolStart/Progress/Result → 正文流里插一行工具活动（chat-demo 页面没有
//                          工具卡片 UI，工具过程以简短文本行呈现）
//   LlmDone              → （一段结束的收口，见 stream_one）
//   LlmFailed/Giveup     → error 帧 + message_stop（页面按错误提示处理）
//   TurnEnd              → message_delta(stop_reason=end_turn) + message_stop

///|
/// 一条 /messages 请求的会话桥：SSE 写回 + 事件翻译。
struct Bridge {
  conn : @http.ServerConnection
  agent : @runtime.Agent
  shared : WebShared
  /// SSE 序列号：content block 的临时 index。
  mut block_index : Int
  /// thinking 块是否已开。
  mut thinking_open : Bool
  /// 正文块是否已开。
  mut text_open : Bool
  /// 是否已经写过块内容（决定正文前要不要补个间隔）。
  mut wrote_any : Bool
  /// 出错收尾时给页面的错误文案。
  mut error_text : String?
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
  self.wrote_any = true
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
/// 工具活动行：在正文流里补一行状态（页面无工具卡片 UI）。
async fn bridge_tool_line(self : Bridge, line : String) -> Unit raise {
  // 先收掉上一个正文块：工具行独立成块，页面上各自成段。
  bridge_close_text(self)
  bridge_text_delta(self, line + "\n\n")
  bridge_close_text(self)
}

///|
/// 把一条 action 翻成 SSE；返回 true 表示流已收尾（TurnEnd）。
async fn bridge_action(self : Bridge, action : @action.AgentAction) -> Bool raise {
  match action {
    @action.TurnStart => {
      self.wrote_any = false
      false
    }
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
      bridge_tool_line(self, "🔧 " + call.name + " …")
      false
    }
    @action.ToolProgress(data) => {
      let text = @message.contents_text(data.content)
      if !text.is_empty() {
        bridge_tool_line(self, "  " + text)
      }
      false
    }
    @action.ToolResult(result) => {
      let text = @message.contents_text(result.content)
      let head = if text.length() > 200 {
        text[:200].to_string() + "…"
      } else {
        text
      }
      bridge_tool_line(
        self,
        if result.is_error {
          "⚠ " + head
        } else {
          "✓ " + head
        },
      )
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
      // thinking/正文块在这里统一收口。
      bridge_close_thinking(self)
      bridge_close_text(self)
      true
    }
    _ => false
  }
}

///|
/// POST /anthropic/v1/messages 的完整处理：读 body → 解析 → 投内核 → SSE 回写。
async fn bridge_messages(
  conn : @http.ServerConnection,
  agent : @runtime.Agent,
  shared : WebShared,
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
  // ── 请求头：模型 / 思考 / 搜索 ──
  let model_header = header_get(headers, "x-pi-moon-model")
  let thinking_header = header_get(headers, "x-pi-moon-thinking")
  let search_header = header_get(headers, "x-pi-moon-search")
  if model_header is Some(model) {
    if model != agent.state.model_id && !model.is_empty() {
      // 页面的模型 id 与内核 models.json 对齐时才切；对不上保持现状。
      let spec : @action.ModelSpec = {
        provider: agent.state.provider_name,
        model_id: model,
        thinking_level: agent.state.thinking_level,
        reasoning: agent.state.model.reasoning,
        capabilities: agent.state.model.capabilities,
        context_window: agent.state.model.context_window,
      }
      agent.enqueue(@action.ModelChanged(spec))
    }
  }
  if thinking_header is Some(flag) {
    let level = if flag == "true" { "high" } else { "off" }
    if level != agent.state.thinking_level {
      agent.enqueue(@action.ThinkingChanged(level))
    }
  }
  if search_header is Some(_) {
    // 搜索开关桥到工具集：MVP 先忽略（内核默认工具集已含可用工具）。
  }
  // ── 投给内核 ──
  // 中断标志复位由 webui 的 observer 做；这里只投输入。
  let expanded = expand_skill_input(input_text, skills) catch { _ => input_text }
  // 附件块 + 文本合成 UserInput。
  if !input_text.is_empty() || input_content.length() > 0 {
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
    if agent.state.phase == @common.Idle {
      shared.abort.val = false
      agent.enqueue(@action.UserMessage({ text: expanded, content: content2, }))
    } else {
      agent.enqueue(
        @action.QueueInput({
          text: expanded,
          content: content2,
          kind: @common.Steer,
        }),
      )
    }
  }
  // ── SSE 响应头 ──
  conn.send_response(200, "OK", extra_headers={
    "Content-Type": "text/event-stream",
    "Cache-Control": "no-cache",
    "Connection": "keep-alive",
    "X-Accel-Buffering": "no",
  })
  let bridge : Bridge = {
    conn,
    agent,
    shared,
    block_index: -1,
    thinking_open: false,
    text_open: false,
    wrote_any: false,
    error_text: None,
  }
  // message_start：内核当前（可能已被头切换）模型。
  bridge_send(
    bridge,
    "message_start",
    "{\"type\":\"message_start\",\"message\":{\"id\":\"" +
    agent.state.session_id +
    "\",\"model\":" +
    bridge_q(agent.state.model_id) +
    ",\"usage\":{\"input_tokens\":0,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":0,\"output_tokens\":0}}}",
  )
  // 消费 action 流：observer（webui 侧）把 action 推进 shared.bridge_events，
  // 这里逐条取出翻成 Anthropic SSE 写回连接，直到 TurnEnd。
  bridge_consume(bridge)
}

///|
/// 桥的 action 消费循环：等 TurnEnd 收尾。中断请求（AbortRequest）导致内核
/// 提前 TurnEnd，这里同样正常收流；连接断了写帧会抛错，由 web_handle 的
/// catch 收掉。
async fn bridge_consume(self : Bridge) -> Unit raise {
  // 游标：bridge_events 是共享队列（旧页面的 /api/send 也会投输入），
  // 桥只消费自己发起回合之后的增量；从当前队尾起步。
  let mut cursor = self.shared.bridge_events.val.length()
  let mut done = false
  let mut ticks = 0
  while !done {
    @async.sleep(60)
    let events = self.shared.bridge_events.val
    if cursor < events.length() {
      let mut i = cursor
      while i < events.length() {
        done = bridge_action(self, events[i]) catch { _ => done }
        if done {
          break
        }
        i = i + 1
      }
      // 消费完把已读部分砍掉：队列只属于当前活跃的桥（同一时刻只有一条
      // /messages 在跑；旧页面 API 的输入也会经过这条路径被翻掉 —— 无妨，
      // 它们是 TurnStart/TurnEnd 之间的合法 action）。
      cursor = events.length()
      if done && events.length() > 64 {
        let remaining : Array[@action.AgentAction] = []
        for j in 64..<events.length() {
          remaining.push(events[j])
        }
        self.shared.bridge_events.val = remaining
        cursor = 64
      }
      ticks = 0
    } else {
      ticks = ticks + 1
      // ~2 分钟没有任何 action：极长工具执行也该有进度；超时说明环死了，
      // 按错误收流，页面能恢复输入。
      if ticks > 2000 {
        self.error_text = Some("服务器长时间没有进展，连接已收尾。请重试。")
        done = true
      }
    }
  }
  // 收尾帧：message_delta + message_stop（错误时先发 error 帧）。
  match self.error_text {
    Some(error) => {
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
/// header 取值（大小写不敏感）。
fn header_get(headers : Map[@http.CaseInsensitiveString, String], name : String) -> String? {
  for entry in headers {
    if entry.0.to_string().to_lower() == name.to_lower() {
      return Some(entry.1)
    }
  }
  None
}
