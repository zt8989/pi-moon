// SSE 流的水位线：把一行行事件累积成一条 assistant 消息。
//
// 这一层是**纯的**（除了 StringBuilder 之外没有 IO），所以能用固定样例断言：
// 文本增量、思考增量、工具调用的分片参数、usage、finish_reason、[DONE]。
//
// 简单的事件（文本 / 思考 / usage / finish / done）直接交给
// `parse_sse_line` —— SSE 协议与各家字段的容忍度由库负责；本文件只额外
// 处理它刻意忽略的 `delta.tool_calls`。

///|
pub(all) enum StreamDelta {
  DeltaNone
  DeltaContent(String)
  DeltaReasoning(String)
  /// 流中失败（anthropic 的 `error` 事件）：文案与错误类别；openai 路径
  /// 不产这个值（其流中报错走 `ApplyOutcome.upstream_error`）。
  DeltaError(String, @common.LlmErrorKind)
} derive(Eq, Debug)

///|
/// 一个正在拼装的工具调用。OpenAI 的流式 tool_calls 是按 `index` 分片的：
/// 第一片带 id/name，后面的片只带 arguments 的增量。
pub(all) struct ToolCallDraft {
  index : Int32
  mut id : String
  mut name : String
  mut arguments : String
}

///|
pub(all) struct StreamAccumulator {
  content : StringBuilder
  reasoning : StringBuilder
  drafts : Array[ToolCallDraft]
  mut usage : TokenUsage?
  mut finish_reason : String?
  mut done : Bool
}

///|
pub fn StreamAccumulator::new() -> StreamAccumulator {
  {
    content: StringBuilder(),
    reasoning: StringBuilder(),
    drafts: [],
    usage: None,
    finish_reason: None,
    done: false,
  }
}

///|
fn StreamAccumulator::draft_at(
  self : StreamAccumulator,
  index : Int32,
) -> ToolCallDraft {
  while self.drafts.length() <= index {
    self.drafts.push({
      index: self.drafts.length(),
      id: "",
      name: "",
      arguments: "",
    })
  }
  self.drafts[index]
}

///|
fn trim_line(line : String) -> String {
  line.trim(chars=" \t\r\n").to_owned()
}

///|
/// 从一行里取 `data:` 之后的部分；不是 data 行返回 None。
fn sse_payload(line : String) -> String? {
  let text = trim_line(line)
  if !text.has_prefix("data:") {
    return None
  }
  Some(trim_line(text[5:].to_owned()))
}

///|
/// `delta.tool_calls` 的增量。库把它归进 `Ignore`，这里补上。
/// 返回：这一行是否真的推进了分片（非空 id / name / arguments）。
fn StreamAccumulator::apply_tool_deltas(
  self : StreamAccumulator,
  json : Json,
) -> Bool {
  let obj = match json {
    Object(obj) => obj
    _ => return false
  }
  let choices = match obj.get("choices") {
    Some(Array(choices)) => choices
    _ => return false
  }
  let choice = match choices {
    [Object(choice), ..] => choice
    _ => return false
  }
  let delta = match choice.get("delta") {
    Some(Object(delta)) => delta
    _ => return false
  }
  let calls = match delta.get("tool_calls") {
    Some(Array(calls)) => calls
    _ => return false
  }
  let mut touched = false
  for item in calls {
    match item {
      Object(call) => {
        let index = match jint(call.get("index")) {
          Some(index) => index
          None => 0
        }
        let draft = self.draft_at(index)
        match jstring(call.get("id")) {
          Some(id) =>
            if !id.is_empty() {
              draft.id = id
              touched = true
            }
          None => ()
        }
        match jobject(call.get("function")) {
          Some(function) => {
            match jstring(function.get("name")) {
              Some(name) => {
                draft.name = draft.name + name
                if !name.is_empty() {
                  touched = true
                }
              }
              None => ()
            }
            match jstring(function.get("arguments")) {
              Some(arguments) => {
                draft.arguments = draft.arguments + arguments
                if !arguments.is_empty() {
                  touched = true
                }
              }
              None => ()
            }
          }
          None => ()
        }
      }
      _ => ()
    }
  }
  touched
}

///|
/// `usage` 块的记账。`usage` 可能出现在两种位置：空 choices 的收尾 chunk
/// （`parse_sse_line` 能认）与**带 choices 的最后一个 chunk**（DeepSeek /
/// 一些网关，`parse_sse_line` 归成 `Ignore`）—— 这里补上后者，两种位置都
/// 能拿到。返回：这一行是否真的记了账（只记非零 usage；`"usage":null` /
/// `{}` / 0 token 都不算 —— 防空包 keepalive，M1）。
fn StreamAccumulator::apply_usage(
  self : StreamAccumulator,
  json : Json,
) -> Bool {
  let obj = match json {
    Object(obj) => obj
    _ => return false
  }
  let usage = match obj.get("usage") {
    Some(Object(usage)) => usage
    _ => return false
  }
  let prompt_tokens = int_field(usage, "prompt_tokens")
  let completion_tokens = int_field(usage, "completion_tokens")
  if prompt_tokens == 0 && completion_tokens == 0 {
    return false
  }
  let reasoning_tokens = match jobject(usage.get("completion_tokens_details")) {
    Some(details) =>
      match jint(details.get("reasoning_tokens")) {
        Some(value) => value
        None => 0
      }
    None =>
      match jint(usage.get("reasoning_tokens")) {
        Some(value) => value
        None => 0
      }
  }
  self.usage = Some(
    TokenUsage::new(prompt_tokens, completion_tokens, reasoning_tokens),
  )
  true
}

///|
/// 一行的消化结果。
///
/// - `delta`：这一行产生的可见增量（若有）；
/// - `progress`：这一行是否算「模型事件」—— idle 截止点续命的唯一依据
///   （#62）；心跳注释 / 空行 / 无载荷 chunk 为 false；
/// - `upstream_error`：`data: {"error":{…}}` 的 message（非 null 的 error
///   对象才算）—— 读行循环拿到它就立即失败，不等 idle 到点。
pub(all) struct ApplyOutcome {
  delta : StreamDelta
  progress : Bool
  upstream_error : String?
} derive(Eq, Debug)

///|
/// 吃进一行 SSE，返回这一行的消化结果。
///
/// 累积与「立刻通知界面」是两件事：状态要累积，界面要逐字。`delta` 只带
/// 文本 / 思考增量，工具调用在结束时才组装。
///
/// 载荷 JSON 只解析一次：工具分片、usage、进度判定共用这一份（修前每行
/// 被独立解析 4 次）。进度判定口径见 `json_has_payload`（fail-open）。
pub fn StreamAccumulator::apply_line(
  self : StreamAccumulator,
  line : String,
) -> ApplyOutcome {
  let payload = sse_payload(line)
  let parsed : Json? = match payload {
    Some(payload) =>
      if payload.is_empty() || payload == "[DONE]" {
        None
      } else {
        try {
          Some(@json.parse(payload))
        } catch {
          _ => None
        }
      }
    None => None
  }
  let tool_touched = match parsed {
    Some(json) => self.apply_tool_deltas(json)
    None => false
  }
  let usage_touched = match parsed {
    Some(json) => self.apply_usage(json)
    None => false
  }
  let event = parse_sse_line(line)
  let delta = match event {
    Some(Content(fragment)) => {
      self.content.write_string(fragment)
      DeltaContent(fragment)
    }
    Some(Reasoning(fragment)) => {
      self.reasoning.write_string(fragment)
      DeltaReasoning(fragment)
    }
    Some(Usage(usage)) => {
      // 与 `apply_usage` 同口径：零 token 的 usage 不覆盖已记到的账 ——
      // 网关 keepalive 带空 usage 时不能把真账冲掉。
      if usage.prompt_tokens > 0 || usage.completion_tokens > 0 {
        self.usage = Some(usage)
      }
      DeltaNone
    }
    Some(Finish(reason)) => {
      self.finish_reason = Some(reason)
      DeltaNone
    }
    Some(Done) => {
      self.done = true
      DeltaNone
    }
    _ => DeltaNone
  }
  // 流中错误（OpenRouter 中途报错形态）：提取出来让读行循环立即收工。
  let upstream_error : String? = match parsed {
    Some(Object(obj)) =>
      match obj.get("error") {
        Some(Object(err)) =>
          match err.get("message") {
            Some(String(message)) =>
              if message.is_empty() {
                Some("上游流中返回 error 对象（无 message）")
              } else {
                Some(message)
              }
            _ => Some("上游流中返回 error 对象（无 message）")
          }
        _ => None
      }
    _ => None
  }
  let progress = match delta {
    DeltaContent(_) | DeltaReasoning(_) => true
    // openai 路径不产 DeltaError（流中报错走 upstream_error）；真产了也算
    // 模型事件（fail-open）。
    DeltaError(_, _) => true
    DeltaNone =>
      match event {
        Some(Done) => true
        Some(Finish(_)) => true
        // usage 只在非零 token 时算进度（与 apply_usage 同口径，M1）。
        Some(Usage(_)) => usage_touched
        _ => tool_touched || usage_touched || json_has_payload(parsed)
      }
  }
  { delta, progress, upstream_error, }
}

///|
/// 接缝 ④：一行 SSE → 协议无关事件 → 累积，返回与 `apply_line` 同形的
/// 消化结果。openai 委托给 `apply_line`（口径逐字节一致，#62/#65 的进度 /
/// 流中报错判定不被多协议重构扰动）；anthropic 走事件解码（anthropic_sse.mbt）：
/// ping / event 行 / 空行不算进度（anthropic 的心跳语义），其余带 type 的
/// data 一律算进度（fail-open，与 openai 侧同一哲学）。
pub fn StreamAccumulator::apply_protocol_line(
  self : StreamAccumulator,
  protocol : Protocol,
  line : String,
) -> ApplyOutcome {
  match protocol {
    OpenaiCompletions => self.apply_line(line)
    // anthropic 的解码器在 anthropic_sse.mbt（接通协议时落地）。
    AnthropicMessages => {
      let events = decode_anthropic_line(line)
      if events.is_empty() {
        // 无事件：可能是心跳（ping / event 行 / 空行），也可能是不认识的
        // 载荷。带 type 字段就算模型事件（fail-open）。
        let progress = anthropic_line_has_type(line)
        return { delta: DeltaNone, progress, upstream_error: None }
      }
      let mut delta : StreamDelta = DeltaNone
      for event in events {
        match self.apply_event(event) {
          DeltaNone => ()
          other => delta = other
        }
      }
      { delta, progress: true, upstream_error: None }
    }
  }
}

///|
/// anthropic 的一行 data 是否带 `type` 字段（进度判定的 fail-open 兜底）。
fn anthropic_line_has_type(line : String) -> Bool {
  let text = line.trim(chars=" \t\r\n")
  if !text.has_prefix("data:") {
    return false
  }
  let payload = text[5:].trim(chars=" \t\r\n").to_owned()
  let json = @json.parse(payload) catch { _ => return false }
  match json {
    Object(obj) =>
      match obj.get("type") {
        Some(String(kind)) => kind != "ping"
        _ => false
      }
    _ => false
  }
}

///|
/// 协议无关的事件 → 累积。返回这一行里「可见」的增量（至多一个；工具 /
/// usage / finish 只累积不上屏）。usage 非零合并：prompt / completion 非 0
/// 才替换，reasoning 取最新 —— anthropic 的 usage 分两拍（message_start 记
/// 初值、message_delta 记终值），openai 单拍结果不变。
fn StreamAccumulator::apply_event(
  self : StreamAccumulator,
  event : SseEvent,
) -> StreamDelta {
  match event {
    Content(fragment) => {
      self.content.write_string(fragment)
      DeltaContent(fragment)
    }
    Reasoning(fragment) => {
      self.reasoning.write_string(fragment)
      DeltaReasoning(fragment)
    }
    Usage(usage) => {
      self.merge_usage(usage)
      DeltaNone
    }
    Finish(reason) => {
      self.finish_reason = Some(reason)
      DeltaNone
    }
    Done => {
      self.done = true
      DeltaNone
    }
    ToolStart(index, id, name, arguments) => {
      let draft = self.draft_at(index)
      if !id.is_empty() {
        draft.id = id
      }
      if !name.is_empty() {
        draft.name = draft.name + name
      }
      if !arguments.is_empty() {
        draft.arguments = draft.arguments + arguments
      }
      DeltaNone
    }
    ToolDelta(index, id, name, arguments) => {
      let draft = self.draft_at(index)
      match id {
        Some(id) => if !id.is_empty() { draft.id = id }
        None => ()
      }
      match name {
        Some(name) => draft.name = draft.name + name
        None => ()
      }
      draft.arguments = draft.arguments + arguments
      DeltaNone
    }
    Error(text, kind) => DeltaError(text, kind)
    Ignore => DeltaNone
  }
}

///|
fn StreamAccumulator::merge_usage(self : StreamAccumulator, usage : TokenUsage) -> Unit {
  let current = match self.usage {
    Some(current) => current
    None => TokenUsage::new(0, 0, 0)
  }
  let prompt = if usage.prompt_tokens > 0 {
    usage.prompt_tokens
  } else {
    current.prompt_tokens
  }
  let completion = if usage.completion_tokens > 0 {
    usage.completion_tokens
  } else {
    current.completion_tokens
  }
  self.usage = Some(TokenUsage::new(prompt, completion, usage.reasoning_tokens))
}

///|
/// anthropic 的一行 SSE → 事件（anthropic_sse.mbt 接通协议时落地）。
fn decode_anthropic_line(line : String) -> Array[SseEvent] {
  let _ = line
  []
}

///|
/// 解析出的 chunk 里有没有「真实载荷」（进度判定的兜底分支，M1）。
///
/// fail-open：新型事件宁可续命，也不能把合法慢流当心跳误杀 —— 只有「空壳」
/// 才不算进度。usage 不在这里判（非零才算，由 `apply_usage` 的返回值定）。
/// - choices 非空：finish_reason 非空串，或 delta 对象里任一非空字段；
/// - choices 空 / 缺：false（usage 已由 `usage_touched` 判过）。
fn json_has_payload(parsed : Json?) -> Bool {
  let json = match parsed {
    Some(json) => json
    None => return false
  }
  let obj = match json {
    Object(obj) => obj
    _ => return false
  }
  match obj.get("choices") {
    Some(Array(choices)) =>
      if choices.is_empty() {
        false
      } else {
        choice_has_payload(choices)
      }
    _ => false
  }
}

///|
/// 第一个 choice 里有没有真实载荷：finish_reason 非空串，或 delta 对象
/// 里任一非空字段。content / reasoning 已由 `delta` 判过，这里补「看不见
/// 但真实」的片。
fn choice_has_payload(choices : Array[Json]) -> Bool {
  let choice = match choices {
    [Object(choice), ..] => choice
    _ => return false
  }
  match choice.get("finish_reason") {
    Some(String(reason)) => if !reason.is_empty() { return true }
    _ => ()
  }
  match choice.get("delta") {
    Some(Object(delta)) => delta_has_payload(delta)
    _ => false
  }
}

///|
/// delta 里任一「非空」字段算载荷（fail-open，M1）：null / "" / [] / {}
/// 一律不算；role 片也走这里（provider 真实输出的第一个事件）。
/// 未知新字段（含 `reasoning` / `reasoning_text` 这类 OpenRouter 口径的
/// 思考增量）算进度 —— 修前的白名单会把这类思考流当心跳挥掉。
/// `tool_calls` 键跳过：非空数组但 id/name/arguments 全空不是进度，
/// 由 `apply_tool_deltas` 的 touched 单独决定（N3，口径一致）。
fn delta_has_payload(delta : Map[String, Json]) -> Bool {
  for key, value in delta {
    if key == "tool_calls" {
      continue
    }
    match value {
      Null => continue
      String(text) => if !text.is_empty() { return true }
      Array(items) => if !items.is_empty() { return true }
      Object(fields) => if !fields.is_empty() { return true }
      _ => return true
    }
  }
  false
}

///|
pub fn StreamAccumulator::text(self : StreamAccumulator) -> String {
  self.content.to_string()
}

///|
pub fn StreamAccumulator::thinking(self : StreamAccumulator) -> String {
  self.reasoning.to_string()
}

///|
/// 组装好的工具调用（只保留有名字的；arguments 为空时补 `{}`）。
pub fn StreamAccumulator::tool_calls(
  self : StreamAccumulator,
) -> Array[@message.ToolCall] {
  let calls : Array[@message.ToolCall] = []
  for draft in self.drafts {
    if draft.name.is_empty() {
      continue
    }
    let id = if draft.id.is_empty() {
      "call_" + draft.index.to_string()
    } else {
      draft.id
    }
    let arguments = if draft.arguments.is_empty() {
      "{}"
    } else {
      draft.arguments
    }
    calls.push({ id, name: draft.name, arguments, })
  }
  calls
}

///|
fn usage_of(raw : TokenUsage, model : PiModelInfo) -> @message.Usage {
  let input = raw.prompt_tokens
  let output = raw.completion_tokens
  let cost = (
      input.to_double() * model.cost_input +
      output.to_double() * model.cost_output
    ) /
    1000000.0
  {
    input_tokens: input,
    output_tokens: output,
    total_tokens: input + output,
    cost_total: cost,
  }
}

///|
/// 把累积下来的东西组装成内核要的 assistant 消息。
///
/// `stop_reason` 用我们的两个约定值：有工具调用 → `toolUse`；否则 `stop` /
/// `length`。`llm.done` 的迁移只看它是否等于 `aborted`，与 provider 的原始
/// `finish_reason` 解耦。
pub fn StreamAccumulator::to_assistant_part(
  self : StreamAccumulator,
  model : PiModelInfo,
) -> @message.AssistantPart {
  let calls = self.tool_calls()
  let content : Array[@message.Content] = []
  let thinking = self.thinking()
  if !thinking.is_empty() {
    content.push(@message.Thinking(thinking))
  }
  let text = self.text()
  if !text.is_empty() {
    content.push(@message.Text(text))
  }
  for call in calls {
    content.push(@message.ToolCallBlock(call))
  }
  let stop_reason = if !calls.is_empty() {
    "toolUse"
  } else {
    match self.finish_reason {
      Some("length") => "length"
      _ => "stop"
    }
  }
  {
    content,
    stop_reason,
    error_message: None,
    usage: match self.usage {
      Some(usage) => Some(usage_of(usage, model))
      None => None
    },
    timestamp: 0L,
  }
}

///|
/// 流结束得「不像话」：没有 content、没有工具、也没见到 finish / [DONE]。
/// 这通常是连接被截断，得按网络错误重试，而不是把一条空消息交给模型。
pub fn StreamAccumulator::is_truncated(self : StreamAccumulator) -> Bool {
  !self.done &&
  self.finish_reason is None &&
  self.text().is_empty() &&
  self.tool_calls().is_empty()
}
