// 端点设置与 SSE 解析 —— 照 conglinyizhi/moonbit-llm-faceoff@0.2.0（MIT）里
// 那一小块纯逻辑搬进来的本地副本。
//
// 为什么不再直接依赖它：faceoff 的 `moon.pkg` 写的是 `supported_targets =
// "+native"`，只要它出现在 import 表里，js 目标连构建计划都排不出来。本项目
// 用到的只有 `Settings`（URL 拼接）、`TokenUsage` 和 `parse_sse_line`，都是纯
// 字符串 / JSON 逻辑，没有任何 IO —— 搬进来既能两端同码，也免得多一层 native
// 依赖。上游行为（字段容错、reasoning 与 content 的优先级）保持原样。

///|
/// OpenAI 兼容端点的连接与生成设置。
pub(all) struct Settings {
  /// Bearer token。空串表示不发 `Authorization`。
  mut api_key : String
  /// API base URL，不带尾斜杠。
  mut base_url : String
  /// 请求体里的 model id。
  mut model : String
  /// 每条请求前拼上去的 system prompt。
  mut system : String
  /// 采样温度，未设置就不发。
  mut temperature : Double?
  /// 生成上限，未设置就不发。
  mut max_tokens : Int?
  /// 单次请求超时（毫秒）。
  mut timeout_ms : Int
  /// 推理开关：勾上就往请求体里带 enable_thinking: true。
  mut enable_thinking : Bool
  /// 另一种风格：reasoning_effort。None 表示不发。
  mut reasoning_effort : String?
} derive(Eq)

///|
/// `chat/completions` 的完整 URL。
pub fn Settings::chat_completions_url(self : Settings) -> String {
  if self.base_url.has_suffix("/") {
    self.base_url + "chat/completions"
  } else {
    self.base_url + "/chat/completions"
  }
}

///|
/// `usage` 块里的 token 账目（分口径：input 不含缓存，缓存单独两栏）。
/// 推理模型单独报 `reasoning_tokens`，它是 output 的子集。
pub(all) struct TokenUsage {
  /// 非缓存输入（openai 的 `prompt_tokens` 含缓存，解析时已减掉）。
  input_tokens : Int
  cache_read_tokens : Int
  cache_creation_tokens : Int
  /// 输出，含 reasoning。
  output_tokens : Int
  reasoning_tokens : Int
} derive(Eq, Debug)

///|
pub fn TokenUsage::new(
  input_tokens : Int,
  cache_read_tokens : Int,
  cache_creation_tokens : Int,
  output_tokens : Int,
  reasoning_tokens : Int,
) -> TokenUsage {
  { input_tokens, cache_read_tokens, cache_creation_tokens, output_tokens, reasoning_tokens, }
}

///|
/// 全部分量为 0（keepalive 空包 `usage:{}` 的判定口径）。
pub fn TokenUsage::is_zero(self : TokenUsage) -> Bool {
  self.input_tokens == 0 &&
  self.cache_read_tokens == 0 &&
  self.cache_creation_tokens == 0 &&
  self.output_tokens == 0 &&
  self.reasoning_tokens == 0
}

///|
/// 流内多拍 usage 的合并（anthropic 的 `message_start` / `message_delta`）：
/// 同一次调用的两拍是快照不是两次调用 —— 来值**非零**的字段替换，否则保留。
/// 跨调用相加是迁移层的事（`@message.add_usage`），不在这里。
pub fn TokenUsage::merge(
  current : TokenUsage?,
  incoming : TokenUsage,
) -> TokenUsage {
  let base = match current {
    Some(base) => base
    None => TokenUsage::new(0, 0, 0, 0, 0)
  }
  {
    input_tokens: if incoming.input_tokens > 0 {
      incoming.input_tokens
    } else {
      base.input_tokens
    },
    cache_read_tokens: if incoming.cache_read_tokens > 0 {
      incoming.cache_read_tokens
    } else {
      base.cache_read_tokens
    },
    cache_creation_tokens: if incoming.cache_creation_tokens > 0 {
      incoming.cache_creation_tokens
    } else {
      base.cache_creation_tokens
    },
    output_tokens: if incoming.output_tokens > 0 {
      incoming.output_tokens
    } else {
      base.output_tokens
    },
    reasoning_tokens: if incoming.reasoning_tokens > 0 {
      incoming.reasoning_tokens
    } else {
      base.reasoning_tokens
    },
  }
}

///|
/// 思考占生成预算的比例，落在 `[0, 1]`。没报 output 时算 0。
pub fn TokenUsage::reasoning_ratio(self : TokenUsage) -> Double {
  if self.output_tokens == 0 {
    0.0
  } else {
    self.reasoning_tokens.to_double() / self.output_tokens.to_double()
  }
}

///|
/// 一条有意义的 SSE 行。
pub(all) enum SseEvent {
  /// 可见回答的增量。
  Content(String)
  /// 思考过程的增量。
  Reasoning(String)
  /// 最后的 `usage` 块（chunk 的 `choices` 为空）。
  Usage(TokenUsage)
  /// 停止原因（`stop` / `length` / `tool_calls` ...）。
  Finish(String)
  /// `[DONE]` 哨兵。
  Done
  /// 工具调用的首片：index、id、名字、已有的初始参数（通常空）。
  ToolStart(Int32, String, String, String)
  /// 工具调用的后续分片：index、id?（非空才替换）、名字增量?、参数增量。
  ToolDelta(Int32, String?, String?, String)
  /// 流中失败（anthropic 的 `error` 事件；openai 路径不产）。
  Error(String, @common.LlmErrorKind)
  /// 看懂了但不需要追踪的行（只有 role 的片、注释 ...）。
  Ignore
} derive(Eq, Debug)

///|
/// 解析一行。`None` 表示「跳过」：空行、注释、或不是 `data:` 的字段。
pub fn parse_sse_line(line : String) -> SseEvent? {
  let text = line.trim(chars=" \t\r\n")
  if text.length() == 0 || text.has_prefix(":") {
    return None
  }
  if !text.has_prefix("data:") {
    return Some(Ignore)
  }
  let payload = text[5:].trim(chars=" \t\r\n").to_owned()
  if payload == "[DONE]" {
    return Some(Done)
  }
  let parsed = @json.parse(payload) catch { _ => return Some(Ignore) }
  Some(parse_stream_chunk(parsed))
}

///|
/// 一个 chunk 里可见回答优先于思考：两者同时出现时，回答才是要计时的那个。
fn parse_stream_chunk(json : Json) -> SseEvent {
  let object = match json {
    Object(object) => object
    _ => return Ignore
  }
  let choices = match object.get("choices") {
    Some(Array(choices)) => choices
    _ => []
  }
  if choices.length() > 0 {
    return parse_choice(choices)
  }
  match object.get("usage") {
    Some(Object(usage)) => Usage(parse_usage(usage))
    _ => Ignore
  }
}

///|
fn parse_choice(choices : Array[Json]) -> SseEvent {
  let choice = match choices {
    [Object(choice), ..] => choice
    _ => return Ignore
  }
  let delta = match choice.get("delta") {
    Some(Object(delta)) => delta
    _ => return Ignore
  }
  match non_empty_string(delta.get("content")) {
    Some(text) => return Content(text)
    None => ()
  }
  match non_empty_string(delta.get("reasoning_content")) {
    Some(text) => return Reasoning(text)
    None => ()
  }
  match non_empty_string(choice.get("finish_reason")) {
    Some(reason) => Finish(reason)
    None => Ignore
  }
}

///|
/// openai 形态 usage 的唯一解析实现（R4 根治：`apply_usage` 与这里共用一份，
/// 两条路径产出的 `TokenUsage` 完全相同）。
///
/// 口径：`prompt_tokens` **含**缓存（要减）；`cached_tokens` 是它的子集；
/// anthropic 的 `input_tokens` 不含缓存（anthropic_sse.mbt 另一形态）。
fn parse_usage(usage : Map[String, Json]) -> TokenUsage {
  let prompt = int_field(usage, "prompt_tokens")
  let details = jobject(usage.get("prompt_tokens_details"))
  // 取第一个「存在」的键（显式 0 也算存在，pi 同语义）：
  // prompt_tokens_details.cached_tokens → prompt_cache_hit_tokens(DeepSeek)
  // → cached_tokens(Kimi 顶层)。
  let cache_read = match details {
    Some(details) =>
      match jint(details.get("cached_tokens")) {
        Some(v) => v
        None => first_present(usage, ["prompt_cache_hit_tokens", "cached_tokens"])
      }
    None => first_present(usage, ["prompt_cache_hit_tokens", "cached_tokens"])
  }
  let cache_write = match details {
    Some(details) => int_field(details, "cache_write_tokens")
    None => 0
  }
  let input = {
    let rest = prompt - cache_read - cache_write
    if rest > 0 {
      rest
    } else {
      0
    }
  }
  let reasoning = match jobject(usage.get("completion_tokens_details")) {
    Some(details) =>
      match jint(details.get("reasoning_tokens")) {
        Some(v) => v
        None => int_field(usage, "reasoning_tokens")
      }
    None => int_field(usage, "reasoning_tokens")
  }
  TokenUsage::new(
    input,
    cache_read,
    cache_write,
    int_field(usage, "completion_tokens"),
    reasoning,
  )
}

///|
/// 按优先级取第一个**存在**的键（值显式 0 也算存在）；都不存在给 0。
fn first_present(obj : Map[String, Json], keys : Array[String]) -> Int {
  for key in keys {
    match jint(obj.get(key)) {
      Some(v) => return v
      None => ()
    }
  }
  0
}

///|
/// 字符串字段：null 与 `""` 都算没有。
fn non_empty_string(value : Json?) -> String? {
  match value {
    Some(String(text)) => if text.length() == 0 { None } else { Some(text) }
    _ => None
  }
}

///|
fn int_field(object : Map[String, Json], key : String) -> Int {
  match object.get(key) {
    Some(Number(number, ..)) => number.to_int()
    _ => 0
  }
}
