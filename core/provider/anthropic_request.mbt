// anthropic-messages 的请求体：把内核的 state 翻译成 `/v1/messages` JSON。
//
// 线格式与 openai 的差异都在这里：system 与 messages 分离；`max_tokens` 必填；
// 工具用 `input_schema` 描述；thinking 按 `compat.forceAdaptiveThinking` 分
// 自适应（`{type:"adaptive"}` + `output_config.effort`）与预算式
// （`{type:"enabled", budget_tokens}`）两套；工具结果折进 user 消息。
// **不发** `stream_options` / `metadata` / `tool_choice`。

///|
/// thinking 块的回传点（单函数）：内核 `Content::Thinking` 不带服务端签名，
/// 而伪造签名恒 400，P1 一律不回传。signature 入内核后只改这一个函数。
fn thinking_blocks(_part : @message.AssistantPart) -> Array[Json] {
  []
}

///|
/// 预算式降级的一次性提示：`build_request_body` 是纯函数不能写 stderr，
/// 文案先记在这根 cell 里，由传输环（stream_completion）取走写一次。
let thinking_notice : @ref.Ref[String] = @ref.Ref("")

///|
/// 取走一次性提示（取后清空，保证一个进程至多打一次）。
fn take_thinking_notice() -> String {
  let text = thinking_notice.val
  thinking_notice.val = ""
  text
}

///|
/// 消息映射（内核 → anthropic 线格式）：返回 (system 块, messages)。
///
/// - 中途 `SystemMsg` 折进 system 数组（Anthropic 无中途 system 角色）；
/// - 纯文本 user 用字符串 content；带 tool_result 的回合用块数组，紧随的
///   UserMsg（steer）并入同一条 user 消息的尾部 text 块；
/// - assistant：thinking 不回传（P1），空 text 块省略，content 全空的消息
///   整条跳过，连续 assistant 合并；
/// - 连续 user（含 tool_result）合并。
fn anthropic_messages_json(
  base_system : String,
  messages : Array[@message.Message],
  system_note~ : String = "",
) -> (Array[Json], Array[Json]) {
  let system_blocks : Array[Json] = []
  if !base_system.is_empty() {
    system_blocks.push(
      jobj([("type", jstr("text")), ("text", jstr(base_system))]),
    )
  }
  let out : Array[Json] = []
  let pending_user : Array[Json] = []
  for message in messages {
    match message {
      @message.SystemMsg(part) =>
        if !part.content.is_empty() {
          system_blocks.push(
            jobj([("type", jstr("text")), ("text", jstr(part.content))]),
          )
        }
      @message.UserMsg(part) => {
        let text = join_text_blocks(part.content)
        if !text.is_empty() {
          pending_user.push(
            jobj([("type", jstr("text")), ("text", jstr(text))]),
          )
        }
      }
      @message.ToolResultMsg(part) =>
        pending_user.push(
          jobj([
            ("type", jstr("tool_result")),
            ("tool_use_id", jstr(part.tool_call_id)),
            ("content", jstr(@message.contents_text(part.content))),
            ("is_error", json_bool(part.is_error)),
          ]),
        )
      @message.AssistantMsg(part) => {
        // user 回合在 assistant 前收口。
        flush_user(out, pending_user)
        let blocks = anthropic_assistant_blocks(part)
        if blocks.is_empty() {
          continue
        }
        if last_role_is_assistant(out) {
          append_to_last_assistant(out, blocks)
        } else {
          out.push(
            jobj([
              ("role", jstr("assistant")),
              ("content", Json::array(blocks)),
            ]),
          )
        }
      }
    }
  }
  flush_user(out, pending_user)
  // per-turn 自主收尾：与中途 SystemMsg 折进 system 数组同一落点（Anthropic
  // 无中途 system 角色），pi-moon 不设 cache_control 断点，追加即尾部。
  if !system_note.is_empty() {
    system_blocks.push(jobj([("type", jstr("text")), ("text", jstr(system_note))]))
  }
  (system_blocks, out)
}

///|
/// 把攒着的 user 块收口成一条 user 消息：全是 text → 字符串 content
/// （纯文本回合）；带 tool_result → 块数组（tool_result 必须紧跟其 tool_use）。
fn flush_user(out : Array[Json], pending : Array[Json]) -> Unit {
  if pending.is_empty() {
    return
  }
  let mut has_tool_result = false
  for block in pending {
    match block {
      Object(obj) =>
        match obj.get("type") {
          Some(String(kind)) => if kind == "tool_result" { has_tool_result = true }
          _ => ()
        }
      _ => ()
    }
  }
  let content = if has_tool_result {
    // Json::array 只借引用，先拷一份再清 pending。
    let blocks : Array[Json] = []
    for block in pending {
      blocks.push(block)
    }
    Json::array(blocks)
  } else {
    let builder = StringBuilder()
    for block in pending {
      match block {
        Object(obj) =>
          match obj.get("text") {
            Some(String(text)) => builder.write_string(text)
            _ => ()
          }
        _ => ()
      }
    }
    jstr(builder.to_string())
  }
  out.push(jobj([("role", jstr("user")), ("content", content)]))
  pending.clear()
}

///|
fn last_role_is_assistant(out : Array[Json]) -> Bool {
  match out.last() {
    Some(Object(obj)) =>
      match obj.get("role") {
        Some(String(role)) => role == "assistant"
        _ => false
      }
    _ => false
  }
}

///|
/// 连续 assistant 合并：块追加进上一条的 content 数组。
fn append_to_last_assistant(out : Array[Json], blocks : Array[Json]) -> Unit {
  match out.last() {
    Some(Object(obj)) =>
      match obj.get("content") {
        Some(Array(items)) =>
          for block in blocks {
            items.push(block)
          }
        _ => ()
      }
    _ => ()
  }
}

///|
/// assistant 一条消息的块序列：text（空块省略）+ tool_use（`input` 是对象，
/// arguments 缺失 / 非法 JSON → `{}`）。thinking 块 P1 不回传。
fn anthropic_assistant_blocks(part : @message.AssistantPart) -> Array[Json] {
  let blocks : Array[Json] = []
  for block in thinking_blocks(part) {
    blocks.push(block)
  }
  for block in part.content {
    match block {
      @message.Text(text) =>
        if !text.is_empty() {
          blocks.push(jobj([("type", jstr("text")), ("text", jstr(text))]))
        }
      @message.ToolCallBlock(call) => {
        let input = if call.arguments.is_empty() {
          Json::object(Map([]))
        } else {
          @json.parse(call.arguments) catch { _ => Json::object(Map([])) }
        }
        blocks.push(
          jobj([
            ("type", jstr("tool_use")),
            ("id", jstr(call.id)),
            ("name", jstr(call.name)),
            ("input", input),
          ]),
        )
      }
      _ => ()
    }
  }
  blocks
}

///|
/// 工具定义：`{name, description, input_schema}`。tools 空 → 调用方省略字段
/// （openai 路径发 `[]` 是 LiteLLM chat/completions 的变通，这里不需要）。
fn anthropic_tools_json(
  tools : Array[@action.PromptToolDefinition],
) -> Array[Json] {
  let out : Array[Json] = []
  for tool in tools {
    out.push(
      jobj([
        ("name", jstr(tool.name)),
        ("description", jstr(tool.description)),
        ("input_schema", tool_parameters(tool)),
      ]),
    )
  }
  out
}

///|
fn is_effort_level(value : String) -> Bool {
  match value {
    "low" | "medium" | "high" | "xhigh" | "max" => true
    _ => false
  }
}

///|
/// 档位 → thinking 预算表（pi `DEFAULT_THINKING_BUDGETS`；`thinkingLevelMap`
/// 不参与，pi 同口径）。high / xhigh / max 一律 16384。
fn thinking_budget_for(level : String) -> Int32 {
  match level {
    "minimal" => 1024
    "low" => 2048
    "medium" => 8192
    _ => 16384
  }
}

///|
/// 不发 thinking 时的总帽：显式 `--max-tokens` > 模型 `maxTokens` > 缺省
/// （官方必填，缺了 400）。
fn anthropic_max_tokens(
  resolved : ResolvedProvider,
  options : ChatOptions,
) -> Int32 {
  match options.max_tokens {
    Some(max) => max
    None =>
      match resolved.model.max_tokens {
        Some(max) => max
        None => DEFAULT_MAX_TOKENS
      }
  }
}

///|
/// pi 的 `adjustMaxTokensForThinking`：`--max-tokens` 是答案预算，总帽 =
/// 答案 + thinking 预算，再按模型帽夹紧；夹到不够时先砍 thinking（至少留
/// 1024 答案），还不够就把总帽抬到 2048 —— 保住官方 `budget_tokens ≥ 1024`
/// 且 `< max_tokens` 的硬约束。返回 (budget, max_tokens)。
fn adjust_max_tokens_for_thinking(
  resolved : ResolvedProvider,
  options : ChatOptions,
  budget : Int32,
) -> (Int32, Int32) {
  let mut max_tokens = match options.max_tokens {
    Some(base) =>
      match resolved.model.max_tokens {
        Some(cap) => if base + budget > cap { cap } else { base + budget }
        None => base + budget
      }
    None =>
      match resolved.model.max_tokens {
        Some(cap) => cap
        None => DEFAULT_MAX_TOKENS
      }
  }
  let mut b = budget
  if max_tokens <= b {
    b = max_tokens - 1024
    if b < 1024 {
      b = 1024
      if max_tokens < 2048 {
        max_tokens = 2048
      }
    }
  }
  (b, max_tokens)
}

///|
/// thinking 参数（按 `compat.forceAdaptiveThinking` 分流）。返回是否发了
/// thinking —— 发了就不能再发 temperature（官方对两者同请求 400）。
///
/// - `level == off`：不发（`disabled` 在 Fable / Mythos / Opus 5.5 / Sonnet 5.5
///   上是 400，省略即官方建议）；
/// - 自适应：`{type:"adaptive"}` + `output_config.effort`（映射字符串且在
///   官方档位集内 → 用之；显式 null → 不发；无映射 → pi 兜底表）；
/// - 预算式：`{type:"enabled", budget_tokens}` + 总帽让位算法；末条 assistant
///   带 tool_use 且无 thinking 块时（P1 不回传 thinking，工具循环里恒成立）
///   省略 thinking 并留一次性提示（LiteLLM 同款降级，官方端点的工具循环不再 400）。
fn apply_anthropic_thinking(
  body : Map[String, Json],
  resolved : ResolvedProvider,
  options : ChatOptions,
  messages : Array[@message.Message],
) -> Bool {
  let model = resolved.model
  if !model.reasoning {
    return false
  }
  let level = match options.thinking_level {
    Some(level) => level
    None => resolved.thinking_level
  }
  if level == "off" {
    return false
  }
  if model.compat.force_adaptive_thinking {
    body["thinking"] = jobj([("type", jstr("adaptive"))])
    match model.thinking_level_map.get(level) {
      Some(Some(effort)) =>
        if is_effort_level(effort) {
          body["output_config"] = jobj([("effort", jstr(effort))])
        }
      // 显式 null：这一档不给 effort，模型用默认。
      Some(None) => ()
      None => {
        // 无映射：pi 的兜底表。
        let effort = match level {
          "minimal" | "low" => "low"
          "medium" => "medium"
          _ => "high"
        }
        body["output_config"] = jobj([("effort", jstr(effort))])
      }
    }
    body["max_tokens"] = jnum(anthropic_max_tokens(resolved, options).to_double())
    return true
  }
  // 预算式降级：官方端点要求带 tool_use 的末条 assistant 以 thinking 块开头。
  if last_assistant_has_bare_tool_use(messages) {
    if thinking_notice.val.is_empty() {
      thinking_notice.val =
        "[provider] anthropic: thinking omitted in tool loop (no signed thinking block)"
    }
    return false
  }
  let budget = thinking_budget_for(level)
  let (budget, max_tokens) = adjust_max_tokens_for_thinking(
    resolved, options, budget,
  )
  body["thinking"] = jobj([
    ("type", jstr("enabled")),
    ("budget_tokens", jnum(budget.to_double())),
  ])
  body["max_tokens"] = jnum(max_tokens.to_double())
  true
}

///|
/// 降级判定：末条 assistant 带 tool_use 且**本次请求不会带 thinking 块**。
/// 判定看回传点 `thinking_blocks(part)`（P1 恒空 → 工具循环里恒降级；
/// signature 入内核后它会给出真块，降级自动停止）。
fn last_assistant_has_bare_tool_use(
  messages : Array[@message.Message],
) -> Bool {
  let mut last : @message.AssistantPart? = None
  for message in messages {
    match message {
      @message.AssistantMsg(part) => last = Some(part)
      _ => ()
    }
  }
  match last {
    Some(part) =>
      !part.tool_calls().is_empty() && thinking_blocks(part).is_empty()
    None => false
  }
}

///|
/// 组一次 `/v1/messages` 请求体。
///
/// 顶层形状：`{model, max_tokens, messages, system?, stream, tools?,
/// thinking?, output_config?, temperature?}`。
pub fn build_anthropic_request_body(
  resolved : ResolvedProvider,
  state : @state.AgentState,
  options : ChatOptions,
  stream : Bool,
  system_note~ : String = "",
) -> Json {
  let body : Map[String, Json] = Map([])
  body["model"] = jstr(resolved.model.id)
  let (system_blocks, messages) = anthropic_messages_json(
    state.prompt.system_prompt,
    state.messages,
    system_note~,
  )
  put_system(body, system_blocks)
  body["messages"] = Json::array(messages)
  body["stream"] = json_bool(stream)
  let tools = anthropic_tools_json(state.prompt.tools)
  if !tools.is_empty() {
    body["tools"] = Json::array(tools)
  }
  let thinking_applied = apply_anthropic_thinking(
    body, resolved, options, state.messages,
  )
  // temperature 与 thinking 互斥：只在本次不发 thinking 时带上。
  if !thinking_applied {
    match options.temperature {
      Some(temperature) => body["temperature"] = jnum(temperature)
      None => ()
    }
    body["max_tokens"] = jnum(anthropic_max_tokens(resolved, options).to_double())
  }
  Json::object(body)
}

///|
/// system 字段：单块用字符串；多块（有中途 system）用 text 块数组；空省略。
fn put_system(body : Map[String, Json], system_blocks : Array[Json]) -> Unit {
  if system_blocks.length() == 1 {
    match system_blocks[0] {
      Object(obj) =>
        body["system"] = obj.get("text").unwrap_or(Json::null())
      _ => ()
    }
  } else if !system_blocks.is_empty() {
    body["system"] = Json::array(system_blocks)
  }
}

///|
/// 摘要请求体：system 是摘要提示，messages 拍平进线格式（实践上是一条
/// user）；无 tools / thinking / temperature，`max_tokens` = 预算（必填）。
pub fn build_anthropic_summary_request_body(
  resolved : ResolvedProvider,
  system_prompt : String,
  messages : Array[@message.Message],
  max_tokens : Int32,
) -> Json {
  let body : Map[String, Json] = Map([])
  body["model"] = jstr(resolved.model.id)
  let (system_blocks, mapped) = anthropic_messages_json(system_prompt, messages)
  put_system(body, system_blocks)
  body["messages"] = Json::array(mapped)
  body["stream"] = json_bool(true)
  body["max_tokens"] = jnum(max_tokens.to_double())
  Json::object(body)
}
