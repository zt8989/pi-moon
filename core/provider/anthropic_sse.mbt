// anthropic-messages 的流解析：一行 SSE → 协议无关事件（`apply_event` 消费）。
//
// 只看 data JSON 的 `type`（不依赖 `event:` 行，兼容省略 event 行的网关）；
// `event:` 行、空行、注释行 → 空表；坏 JSON / 缺 type → 空表（与 openai
// 路径同容忍度）。事件序列与帧格式与 pi-moon 自己的服务端桥
// （cmd/pi-moon/webpage_stream.mbt）一致，可以互为回放夹具。
//
// 已知边界：多行 data 不支持（帧框架按行读，与 openai 路径同限）。

///|
/// 接缝 ④（anthropic 侧）。
fn decode_anthropic_line(line : String) -> Array[SseEvent] {
  let text = line.trim(chars=" \t\r\n")
  if !text.has_prefix("data:") {
    return []
  }
  let payload = text[5:].trim(chars=" \t\r\n").to_owned()
  if payload.is_empty() {
    return []
  }
  let json = @json.parse(payload) catch { _ => return [] }
  let obj = match json {
    Object(obj) => obj
    _ => return []
  }
  let kind = match obj.get("type") {
    Some(String(kind)) => kind
    _ => return []
  }
  match kind {
    "message_start" => decode_message_start(obj)
    "content_block_start" => decode_block_start(obj)
    "content_block_delta" => decode_block_delta(obj)
    "message_delta" => decode_message_delta(obj)
    "message_stop" => [Done]
    // ping / content_block_stop：无产出（分片在 tool_calls() 时组装）。
    "ping" | "content_block_stop" => []
    "error" => decode_error_event(obj)
    _ => []
  }
}

///|
/// anthropic 形态 usage 的唯一解析（`message_start` / `message_delta` 两处
/// 共用）：`input_tokens` **不含**缓存，直接取（与 openai 的 `prompt_tokens`
/// 含缓存相反）；cache 两栏单独取；`reasoning` 由调用方给（start 恒 0）。
fn anthropic_usage(usage : Map[String, Json], reasoning : Int) -> TokenUsage {
  TokenUsage::new(
    int_field(usage, "input_tokens"),
    int_field(usage, "cache_read_input_tokens"),
    int_field(usage, "cache_creation_input_tokens"),
    int_field(usage, "output_tokens"),
    reasoning,
  )
}

///|
/// `message_start`：usage 初值（input / cache 两栏有值，output 还是 0）。
fn decode_message_start(obj : Map[String, Json]) -> Array[SseEvent] {
  match obj.get("message") {
    Some(Object(message)) =>
      match message.get("usage") {
        Some(Object(usage)) => [Usage(anthropic_usage(usage, 0))]
        _ => []
      }
    _ => []
  }
}

///|
/// `content_block_start`：text / thinking 首片、tool_use 的 id+name+初始 input。
/// `redacted_thinking` / `server_tool_use` / 未知块不产出。
fn decode_block_start(obj : Map[String, Json]) -> Array[SseEvent] {
  let index = int_field(obj, "index")
  let block = match obj.get("content_block") {
    Some(Object(block)) => block
    _ => return []
  }
  let kind = match block.get("type") {
    Some(String(kind)) => kind
    _ => return []
  }
  match kind {
    "text" =>
      match non_empty_string(block.get("text")) {
        Some(text) => [Content(text)]
        None => []
      }
    "thinking" =>
      match non_empty_string(block.get("thinking")) {
        Some(text) => [Reasoning(text)]
        None => []
      }
    "tool_use" => {
      let id = jstring(block.get("id")).unwrap_or("")
      let name = jstring(block.get("name")).unwrap_or("")
      // input 非空对象 → 初始参数串；`{}` 视为空（增量随后到达）。
      let arguments = match block.get("input") {
        Some(Object(input)) =>
          if input.length() > 0 {
            Json::object(input).stringify()
          } else {
            ""
          }
        _ => ""
      }
      [ToolStart(index, id, name, arguments)]
    }
    _ => []
  }
}

///|
/// `content_block_delta`：text_delta / thinking_delta / input_json_delta。
/// `signature_delta` 丢弃（P1 无处放、伪造签名恒 400）；`citations_delta` /
/// 未知增量忽略。
fn decode_block_delta(obj : Map[String, Json]) -> Array[SseEvent] {
  let index = int_field(obj, "index")
  let delta = match obj.get("delta") {
    Some(Object(delta)) => delta
    _ => return []
  }
  let kind = match delta.get("type") {
    Some(String(kind)) => kind
    _ => return []
  }
  match kind {
    "text_delta" =>
      match non_empty_string(delta.get("text")) {
        Some(text) => [Content(text)]
        None => []
      }
    "thinking_delta" =>
      match non_empty_string(delta.get("thinking")) {
        Some(text) => [Reasoning(text)]
        None => []
      }
    "input_json_delta" => [
      ToolDelta(
        index,
        None,
        None,
        jstring(delta.get("partial_json")).unwrap_or(""),
      ),
    ]
    _ => []
  }
}

///|
/// `message_delta`：stop_reason 终值 + usage 终值（非 null 字段替换）。
fn decode_message_delta(obj : Map[String, Json]) -> Array[SseEvent] {
  let events : Array[SseEvent] = []
  match obj.get("delta") {
    Some(Object(delta)) =>
      match delta.get("stop_reason") {
        Some(String(reason)) =>
          match map_stop_reason(reason, delta) {
            Some(event) => events.push(event)
            None => ()
          }
        _ => ()
      }
    _ => ()
  }
  match obj.get("usage") {
    Some(Object(usage)) => events.push(Usage(anthropic_delta_usage(usage)))
    Some(_) | None => ()
  }
  events
}

///|
/// `stop_reason` → 内核口径：`end_turn` / `stop_sequence` / `pause_turn` →
/// `stop`；`max_tokens` → `length`；`tool_use` → `toolUse`；`refusal` /
/// 上下文超限 → Error(Model)（不可重试）；未知 → `stop`。
fn map_stop_reason(
  reason : String,
  delta : Map[String, Json],
) -> SseEvent? {
  match reason {
    "end_turn" | "stop_sequence" | "pause_turn" => Some(Finish("stop"))
    "max_tokens" => Some(Finish("length"))
    "tool_use" => Some(Finish("toolUse"))
    "refusal" => {
      let explanation = match delta.get("stop_details") {
        Some(Object(details)) =>
          jstring(details.get("explanation")).unwrap_or("")
        _ => ""
      }
      let text = if explanation.is_empty() {
        "model refused"
      } else {
        "model refused: " + explanation
      }
      Some(Error(text, @common.Model))
    }
    // 文案带 "prompt is too long"：looks_like_context_overflow 依它触发压缩。
    "model_context_window_exceeded" =>
      Some(
        Error(
          "prompt is too long (model_context_window_exceeded)",
          @common.Model,
        ),
      )
    _ => Some(Finish("stop"))
  }
}

///|
/// message_delta 的 usage：非 null 字段替换由累积器的
/// `TokenUsage::merge`（非零替换）负责；
/// `output_tokens_details.thinking_tokens` → reasoning。缺失的维度给 0，
/// 由合并语义保留 message_start 的初值。
fn anthropic_delta_usage(usage : Map[String, Json]) -> TokenUsage {
  let reasoning = match usage.get("output_tokens_details") {
    Some(Object(details)) => int_field(details, "thinking_tokens")
    _ => 0
  }
  anthropic_usage(usage, reasoning)
}

///|
/// 流中 `error` 事件（流已 200 后的失败）：文案带 `error.message` 原样，
/// kind 按表 —— `overloaded_error` / `api_error` / `rate_limit_error` →
/// Network；`timeout_error` → Timeout；`authentication_error` /
/// `permission_error` / `billing_error` → Auth；其余 → Model。
fn decode_error_event(obj : Map[String, Json]) -> Array[SseEvent] {
  let error = match obj.get("error") {
    Some(Object(error)) => error
    _ => return []
  }
  let kind_text = match error.get("type") {
    Some(String(t)) => t
    _ => return []
  }
  let message = jstring(error.get("message")).unwrap_or("")
  let kind : @common.LlmErrorKind = match kind_text {
    "overloaded_error" | "api_error" | "rate_limit_error" => @common.Network
    "timeout_error" => @common.Timeout
    "authentication_error" | "permission_error" | "billing_error" =>
      @common.Auth
    _ => @common.Model
  }
  [Error("stream error: " + kind_text + ": " + message, kind)]
}
