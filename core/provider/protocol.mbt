// 上游协议：一个枚举 + 五个纯函数接缝（URL / 请求头 / 请求体 / 流事件解码 /
// HTTP 错误信封）。传输环、空闲超时、中断轮询、累积器、usage→cost、错误分类
// →kind、hooks 全部共用；每个协议只写「线格式」的那五个接缝。
//
// 判别键沿用 pi 的模型级 `api`（provider 级是缺省）：`openai-completions` |
// `anthropic-messages`。加一个协议 = 加一个 variant 与五处 match 臂。

///|
/// Anthropic Messages API 必填 `max_tokens`；模型目录没写 `maxTokens` 的
/// 自定义模型用它兜底（约一次中等长度的回答）。
pub const DEFAULT_MAX_TOKENS : Int32 = 8192

///|
pub(all) enum Protocol {
  /// api: `openai-completions`（缺省）：`/chat/completions` 线格式。
  OpenaiCompletions
  /// api: `anthropic-messages`：Anthropic `/v1/messages` 线格式。
  AnthropicMessages
} derive(Eq, Debug)

///|
/// `api` 判别键 → 协议。认识不全时把原值报回（`resolve` 会给出
/// `UnsupportedApi`），`openai-responses` 之类仍被明确拒绝。
pub fn Protocol::from_api(api : String) -> Result[Protocol, String] {
  if api.has_prefix("openai-completions") {
    Ok(OpenaiCompletions)
  } else if api.has_prefix("anthropic-messages") {
    Ok(AnthropicMessages)
  } else {
    Err(api)
  }
}

///|
/// 协议的 `api` 判别键文本（`--list-models` / 报错文案用）。
pub fn Protocol::name(self : Protocol) -> String {
  match self {
    OpenaiCompletions => "openai-completions"
    AnthropicMessages => "anthropic-messages"
  }
}

///|
/// 接缝 ①：一次对话请求的完整 URL。
///
/// - openai：现逻辑原样搬入（容忍尾斜杠，字节不变）。
/// - anthropic：归一尾斜杠后，以 `/v1` 结尾 → +`/messages`（pi 的 SDK 不重复
///   拼 `/v1`；网关探针证实 `/v1/v1/messages` 是 404），否则 → +`/v1/messages`。
pub fn Protocol::url(self : Protocol, base_url : String) -> String {
  match self {
    OpenaiCompletions =>
      if base_url.has_suffix("/") {
        base_url + "chat/completions"
      } else {
        base_url + "/chat/completions"
      }
    AnthropicMessages => {
      let base = trim_trailing_slashes(base_url)
      if base.has_suffix("/v1") {
        base + "/messages"
      } else {
        base + "/v1/messages"
      }
    }
  }
}

///|
fn trim_trailing_slashes(url : String) -> String {
  let mut out = url
  while out.has_suffix("/") {
    out = out[:out.length() - 1].to_owned()
  }
  out
}
