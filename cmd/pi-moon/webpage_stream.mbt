// POST /anthropic/v1/messages —— 桥的主路径。
//
// 请求 → 绑定条目（x-pi-moon-session，webpage_session.mbt）→ 提取最后一条 user 输入
// （附件还原）→ 认领 / 投递给条目的 Agent → 从条目的事件日志里逐条取出 action
// 翻成 Anthropic SSE 写回连接 → TurnEnd 收尾。
//
// 连接只是日志读者：断开（页面停止 / 刷新 / 断网）只让读者走人，回合照跑、
// 照常落盘，不触发任何中断（#46 的边界，见 README）。静默期每 15 s 写一条
// `: keepalive` 注释行保活（issue #80）；连接层写失败即摘读者，不按静默收流。
//
// 事件映射（内核 action → Anthropic 流）：
//   TurnStart            → message_start（model=本轮生效模型：头切换成功则为切换后的）+ content_block_start(thinking)
//   LlmThinking(delta)   → content_block_delta(thinking_delta)
//   LlmStarted           → （正文块开始）content_block_start(text) + thinking 块关闭
//   LlmDelta(text)       → content_block_delta(text_delta)
//   ToolStart            → content_block_start(pi_tool)：工具卡片（id / name / args 摘要），
//                          thinking / 正文先收口；卡片独立成块，不再拼正文文本行
//   ToolProgress         → content_block_delta(pi_tool_delta)：进度摘录整体替换卡片文本
//   ToolResult           → content_block_delta(pi_tool_delta)：结果摘录 + status(ok|error)
//                          + content_block_stop（没有 ToolStart 的结果也补开一张卡片）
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
  /// 还没收到结果的工具卡片：工具调用 id → 该块的 index（并发工具各自一卡）。
  tools : Map[String, Int]
  /// 出错收尾时给页面的错误文案。
  mut error_text : String?
  /// 泵循环节拍（生产用常量；wbtest 注入小值让心跳在百毫秒内可见）。
  pump : BridgePump
}

///|
/// 工具卡片里参数原文的摘录上限（字符数）：只留头部（命令 / 路径通常在开头）。
let pi_tool_args_limit : Int = 400

///|
/// 工具卡片里进度 / 结果摘录的上限（字符数）：只留尾部（bash 的报错通常在末尾）。
let pi_tool_output_limit : Int = 2000

///|
/// 泵循环节拍。生产用 web_default_pump（常量）；wbtest 注入小值让心跳在百毫秒内可见。
struct BridgePump {
  /// 轮询间隔（毫秒）：事件日志没有推送通知，只能按这个节拍看一眼。
  poll_ms : Int32
  /// 静默多久写一条心跳（毫秒，单调时钟）。
  keepalive_ms : Int64
}

///|
/// 轮询间隔。
const WEB_PUMP_POLL_MS : Int32 = 60

///|
/// 静默心跳周期：15 s。要压过常见中间层的空闲超时（nginx proxy_read_timeout 默认 60 s、
/// 各类 LB 30–60 s、Firefox network.http.response.timeout 300 s），又不至于刷 socket。
/// issue #80：删掉按静默收流的看门狗后，连接层的保活全靠它。
const WEB_KEEPALIVE_MS : Int64 = 15000L

///|
fn web_default_pump() -> BridgePump {
  { poll_ms: WEB_PUMP_POLL_MS, keepalive_ms: WEB_KEEPALIVE_MS }
}

///|
/// 心跳帧：SSE 注释行。WHATWG 规定冒号开头的行忽略；页面解析器（sse.ts processLine /
/// 内嵌 webpage_text_92_c27）对 `:` 开头的行直接返回 null，dispatch 只在攒到 data 时才
/// 派发——这条帧在页面侧是 0 个事件。带结尾空行与 bridge_frame 同一收尾口径：Bridge 的
/// 每次写入都以空行结束，页面行缓冲在写入之间恒为空。
fn bridge_keepalive_frame() -> String {
  ": keepalive\n\n"
}

///|
/// 工具参数摘要：超长只留头部（400 个字符），尾部补省略号。
/// 按字符迭代计数，不劈开代理对（emoji 占 2 个 UTF-16 单元）。
fn bridge_args_excerpt(text : String) -> String {
  let buf = StringBuilder()
  let mut count = 0
  let mut cut = false
  for ch in text {
    if count >= pi_tool_args_limit {
      cut = true
      break
    }
    buf.write_char(ch)
    count = count + 1
  }
  if cut {
    buf.write_char('…')
  }
  buf.to_string()
}

///|
/// 工具输出摘录：超长只留尾部（2000 个字符，命令输出越靠后越有用），前面补省略号。
/// 进度快照与结果都过它，卡片文本因此有上限；按字符切，不劈代理对。
fn bridge_output_excerpt(text : String) -> String {
  // length() 是 UTF-16 单元数，恒 ≥ 字符数：小文本直接返回，不走两遍扫描。
  if text.length() <= pi_tool_output_limit {
    return text
  }
  let mut total = 0
  for _ in text {
    total = total + 1
  }
  if total <= pi_tool_output_limit {
    return text
  }
  let buf = StringBuilder()
  buf.write_char('…')
  let mut index = 0
  for ch in text {
    if index >= total - pi_tool_output_limit {
      buf.write_char(ch)
    }
    index = index + 1
  }
  buf.to_string()
}

///|
/// 结果摘录：尾部 2000 字符照旧；头尾截断后标记在文本中段、会被尾部摘录裁掉
/// 时，把标记补回最前面，让卡片看得到「有省略 + 完整输出路径」。标记格式
/// 只在 core/tools 一处定义（find_truncation_marker），这里不重复解析。
fn bridge_result_excerpt(text : String) -> String {
  let excerpt = bridge_output_excerpt(text)
  match @tools.find_truncation_marker(text) {
    Some(marker) =>
      if excerpt.contains(marker) {
        excerpt
      } else {
        marker + "\n…\n" + excerpt
      }
    None => excerpt
  }
}

///|
/// 工具卡片块的 content_block_start 载荷（原子下发 id / name / args，status=wip）。
fn bridge_tool_start_json(index : Int, id : String, name : String, args : String) -> String {
  "{\"type\":\"content_block_start\",\"index\":" +
  index.to_string() +
  ",\"content_block\":{\"type\":\"pi_tool\",\"id\":" +
  bridge_q(id) +
  ",\"name\":" +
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
/// 工具卡片块的 content_block_stop 载荷。
fn bridge_tool_stop_json(index : Int) -> String {
  "{\"type\":\"content_block_stop\",\"index\":" + index.to_string() + "}"
}

///|
/// 工具事件 → pi_tool 块的 SSE 帧。纯状态机，不含 socket：单测直接拿它验帧序列。
///
/// `open` 是「还没出结果的卡片：tool_call_id → 块 index」，就地更新；
/// 返回 (新块序号, 帧列表)。按 id 寻址，并发工具各占一个 index、各自开闭；
/// 没有 ToolStart 的结果（中断批次时内核给剩余调用补的失败结果）也补开一张卡片。
fn pi_tool_event_frames(
  block_index : Int,
  open : Map[String, Int],
  action : @action.AgentAction,
) -> (Int, Array[(String, String)]) {
  let frames : Array[(String, String)] = []
  match action {
    @action.ToolStart(call) => {
      let index = block_index + 1
      open.set(call.id, index)
      frames.push(
        (
          "content_block_start",
          bridge_tool_start_json(
            index,
            call.id,
            call.name,
            bridge_args_excerpt(call.arguments),
          ),
        ),
      )
      (index, frames)
    }
    @action.ToolProgress(data) => {
      // 进度是「当前全文的尾部截断」快照：整体替换卡片文本，不做追加。
      match open.get(data.tool_call_id) {
        Some(index) => {
          let text = @message.contents_text(data.content)
          if !text.is_empty() {
            frames.push(
              (
                "content_block_delta",
                bridge_tool_delta_json(index, "wip", bridge_output_excerpt(text)),
              ),
            )
          }
        }
        None => ()
      }
      (block_index, frames)
    }
    @action.ToolResult(result) => {
      let (next_index, index) = match open.remove_and_get(result.tool_call_id) {
        Some(index) => (block_index, index)
        None => {
          // 没有对应 ToolStart：补开一张卡片（参数为空），再走同一条收口路径。
          let index = block_index + 1
          frames.push(
            (
              "content_block_start",
              bridge_tool_start_json(index, result.tool_call_id, result.tool_name, ""),
            ),
          )
          (index, index)
        }
      }
      frames.push(
        (
          "content_block_delta",
          bridge_tool_delta_json(
            index,
            if result.is_error {
              "error"
            } else {
              "ok"
            },
            bridge_result_excerpt(@message.contents_text(result.content)),
          ),
        ),
      )
      frames.push(("content_block_stop", bridge_tool_stop_json(index)))
      (next_index, frames)
    }
    _ => (block_index, frames)
  }
}

///|
/// 收掉还没出结果的工具卡片（批次被中断 / 出错收尾时）：每个开着的 index 一帧 stop。
/// 页面按「流已结束但卡片还是 wip」呈现为已中断。
fn pi_tool_close_frames(open : Map[String, Int]) -> Array[(String, String)] {
  let frames : Array[(String, String)] = []
  for index in open.values() {
    frames.push(("content_block_stop", bridge_tool_stop_json(index)))
  }
  open.clear()
  frames
}

///|
/// 写一段原始 SSE 文本并 flush —— 帧与心跳注释行的唯一出口。写失败（连接断了）从这里
/// 上抛：外层 catch 摘读者，回合照跑、照常落盘（#52 语义）。
async fn bridge_write_raw(self : Bridge, text : String) -> Unit raise {
  self.conn.write_string(text)
  self.conn.flush()
}

///|
/// 写一帧 SSE 并 flush。
async fn bridge_send(self : Bridge, event_type : String, json : String) -> Unit raise {
  bridge_write_raw(self, bridge_frame(event_type, json))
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
/// 逐帧写出一批 (event_type, json)。
async fn bridge_send_frames(
  self : Bridge,
  frames : Array[(String, String)],
) -> Unit raise {
  for frame in frames {
    bridge_send(self, frame.0, frame.1)
  }
}

///|
/// 把一个工具 action 落到 SSE 帧上：先拿纯状态机算帧（pi_tool_event_frames），
/// 开了新卡片（块序号前进）就把 thinking / 正文先收口，再逐帧写出。
async fn bridge_tool_action(self : Bridge, action : @action.AgentAction) -> Unit raise {
  let (next_index, frames) = pi_tool_event_frames(self.block_index, self.tools, action)
  // 关块用的 self.block_index 还是旧值（thinking / 正文块的 index），必须先收口再改序号。
  if next_index > self.block_index {
    bridge_close_thinking(self)
    bridge_close_text(self)
  }
  self.block_index = next_index
  bridge_send_frames(self, frames)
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
    @action.ToolStart(_) | @action.ToolProgress(_) | @action.ToolResult(_) => {
      bridge_tool_action(self, action)
      false
    }
    @action.LlmFailed(data) => {
      self.error_text = Some(data.error)
      false
    }
    @action.LlmStarted => {
      // 新一次尝试开始：上一次可重试失败已被内核消化（重试不开新容器），
      // 不清掉的话重试成功后收尾仍带陈旧 error 帧，完整回复会被页面标红。
      // 最终仍失败会由末次 LlmFailed / LlmGiveup 再置回（生产不发 LlmGiveup）。
      self.error_text = None
      false
    }
    @action.LlmGiveup(data) => {
      self.error_text = Some(data.error)
      false
    }
    @action.TurnEnd => {
      // thinking / 正文块在这里收口；还开着（没出结果）的工具卡片也收掉。
      bridge_close_thinking(self)
      bridge_close_text(self)
      bridge_send_frames(self, pi_tool_close_frames(self.tools))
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
  pump~ : BridgePump = web_default_pump(),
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
    tools: Map([]),
    error_text: None,
    pump,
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
///   ③ 静默心跳：无 action 的 tick 每 keepalive_ms 写一条 `: keepalive` 注释行
///      保活（issue #80）；连接层写失败上抛、由 defer 摘读者。不按静默收流：
///      长静默的工具（sleep、静默编译、无输出的测试套件）是正常回合 —— bash
///      只在管道读到字节时才发进度，静默证明不了环死了。
async fn bridge_consume(self : Bridge, queued : Bool) -> Unit raise {
  let entry = self.entry
  let started = @sys.now()
  let mut skipping = queued
  // 上次活动（写完一批 action 或写过一条心跳）的单调时刻：静默心跳从这里起算。
  let mut last_activity = @async.now()
  let mut done = false
  while !done {
    @async.sleep(self.pump.poll_ms)
    let last_abs = entry.base.val + entry.events.val.length()
    if self.cursor.val < last_abs {
      while self.cursor.val < last_abs && !done {
        // 索引必须现读 entry.base：bridge_action 写 socket 是挂起点，挂起期间
        // janitor 可能裁剪日志（base 前移、events 换新数组），用旧快照算下标
        // 会越界。裁剪只丢所有读者已读的前缀，本读者的 cursor 永远 ≥ base，
        // cursor - base 现算恒合法。
        let action = entry.events.val[self.cursor.val - entry.base.val]
        self.cursor.val = self.cursor.val + 1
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
      // 这一批 action 写完（写 socket 是挂起点）才算活动结束。
      last_activity = @async.now()
    }
    // 排队等待是绝对时限：不论上一回合是否还在出字。
    if skipping && @sys.now() - started > WEB_FOLLOWUP_WAIT_MS.to_int64() {
      self.error_text = Some(
        "上一回合仍在运行，本条消息已排队等候 3 分钟。它会在上一回合结束后自动处理并保存到会话记录，本页面不再显示其回复；请勿重复发送。",
      )
      done = true
    }
    // 静默心跳：本 tick 没有新 action、距上次活动满一个周期才写；本 tick 已要
    // 收流（排队超时）就不再多发一条。静默 ≠ 环死了 —— bash 工具只在管道读到
    // 字节时才发 ToolProgress，`sleep 300` 整段静默是正常回合（issue #80）。
    // 写失败同样上抛：外层摘读者，回合照跑、照常落盘。
    if !done && @async.now() - last_activity >= self.pump.keepalive_ms {
      bridge_write_raw(self, bridge_keepalive_frame())
      last_activity = @async.now()
    }
  }
  web_finish_stream(self)
}

///|
/// 收尾帧：error（若有）→ message_delta(end_turn) → message_stop → 结束响应。
async fn web_finish_stream(self : Bridge) -> Unit raise {
  match self.error_text {
    Some(error) => {
      bridge_close_thinking(self)
      bridge_close_text(self)
      bridge_send_frames(self, pi_tool_close_frames(self.tools))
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
