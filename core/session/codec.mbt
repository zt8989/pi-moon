// 会话 JSONL 的编解码。
//
// 一行一个记录（`op` 区分）：
//   - `prompt.init` / `model.init`  装载段，各一条（最后一次出现的那条生效）
//   - `add`                        轨迹节点首次出现（带 seq 与完整字段）
//   - `close`                      节点闭合补丁（id / status / ended_at）
//   - `message`                    一条对话消息（回放 messages，零 token）
//
// 轨迹用 add + close 而不是每次都写整棵树：长会话里只有新节点和「刚闭合」的
// 节点会产生新行，文件不会二次膨胀。坏行（崩溃时截断的半行）在回放时跳过。

///|
fn jstr(value : String) -> Json {
  Json::string(value)
}

///|
fn jbool(value : Bool) -> Json {
  Json::boolean(value)
}

///|
fn jint(value : Int32) -> Json {
  Json::number(value.to_double())
}

///|
fn jint64(value : Int64) -> Json {
  Json::number(value.to_double())
}

///|
fn jobj(entries : Array[(String, Json)]) -> Json {
  let map : Map[String, Json] = Map([])
  for pair in entries {
    let (key, value) = pair
    map[key] = value
  }
  Json::object(map)
}

///|
fn jarr(items : Array[Json]) -> Json {
  Json::array(items)
}

///|
fn optional_string(value : String?) -> Json {
  match value {
    Some(text) => jstr(text)
    None => Json::null()
  }
}

///|
fn obj_field(obj : Map[String, Json], key : String) -> Json {
  match obj.get(key) {
    Some(value) => value
    None => Json::null()
  }
}

///|
fn field_string(obj : Map[String, Json], key : String) -> String? {
  match obj.get(key) {
    Some(String(text)) => Some(text)
    _ => None
  }
}

///|
fn field_string_or(
  obj : Map[String, Json],
  key : String,
  fallback : String,
) -> String {
  match field_string(obj, key) {
    Some(text) => text
    None => fallback
  }
}

///|
fn field_object(obj : Map[String, Json], key : String) -> Map[String, Json]? {
  match obj.get(key) {
    Some(Object(value)) => Some(value)
    _ => None
  }
}

///|
fn field_array(obj : Map[String, Json], key : String) -> Array[Json]? {
  match obj.get(key) {
    Some(Array(items)) => Some(items)
    _ => None
  }
}

///|
fn field_int(obj : Map[String, Json], key : String) -> Int32? {
  match obj.get(key) {
    Some(Number(value, ..)) => Some(value.to_int())
    _ => None
  }
}

///|
fn field_int64(obj : Map[String, Json], key : String) -> Int64? {
  match obj.get(key) {
    Some(Number(value, ..)) => Some(value.to_int64())
    _ => None
  }
}

///|
fn field_bool(obj : Map[String, Json], key : String) -> Bool? {
  match obj.get(key) {
    Some(True) => Some(true)
    Some(False) => Some(false)
    _ => None
  }
}

// ─── 消息 ────────────────────────────────────────────────────────────────────

///|
fn encode_content(content : @message.Content) -> Json {
  match content {
    @message.Text(text) => jobj([("type", jstr("text")), ("text", jstr(text))])
    @message.Thinking(text) =>
      jobj([("type", jstr("thinking")), ("text", jstr(text))])
    @message.ToolCallBlock(call) =>
      jobj([
        ("type", jstr("tool_call")),
        ("id", jstr(call.id)),
        ("name", jstr(call.name)),
        ("arguments", jstr(call.arguments)),
      ])
    @message.Image(url) => jobj([("type", jstr("image")), ("url", jstr(url))])
  }
}

///|
fn decode_content(json : Json) -> @message.Content? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  let kind = field_string_or(obj, "type", "")
  match kind {
    "text" => Some(@message.Text(field_string_or(obj, "text", "")))
    "thinking" => Some(@message.Thinking(field_string_or(obj, "text", "")))
    "tool_call" =>
      Some(
        @message.ToolCallBlock({
          id: field_string_or(obj, "id", ""),
          name: field_string_or(obj, "name", ""),
          arguments: field_string_or(obj, "arguments", ""),
        }),
      )
    "image" => Some(@message.Image(field_string_or(obj, "url", "")))
    _ => None
  }
}

///|
fn encode_contents(contents : Array[@message.Content]) -> Json {
  let items : Array[Json] = []
  for content in contents {
    items.push(encode_content(content))
  }
  jarr(items)
}

///|
fn decode_contents(
  obj : Map[String, Json],
  key : String,
) -> Array[@message.Content] {
  let out : Array[@message.Content] = []
  match field_array(obj, key) {
    Some(items) =>
      for item in items {
        match decode_content(item) {
          Some(content) => out.push(content)
          None => ()
        }
      }
    None => ()
  }
  out
}

///|
fn encode_usage(usage : @message.Usage?) -> Json {
  match usage {
    Some(usage) =>
      jobj([
        ("input_tokens", jint(usage.input_tokens)),
        ("cache_read_tokens", jint(usage.cache_read_tokens)),
        ("cache_creation_tokens", jint(usage.cache_creation_tokens)),
        ("output_tokens", jint(usage.output_tokens)),
        ("reasoning_tokens", jint(usage.reasoning_tokens)),
        ("total_tokens", jint(usage.total_tokens)),
        ("cost_total", Json::number(usage.cost_total)),
      ])
    None => Json::null()
  }
}

///|
fn decode_usage(json : Json) -> @message.Usage? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  Some({
    // 修前落盘的旧文件只有 4 键：三个缓存 / 思考键缺省 0。
    input_tokens: field_int(obj, "input_tokens").unwrap_or(0),
    cache_read_tokens: field_int(obj, "cache_read_tokens").unwrap_or(0),
    cache_creation_tokens: field_int(obj, "cache_creation_tokens").unwrap_or(
      0,
    ),
    output_tokens: field_int(obj, "output_tokens").unwrap_or(0),
    reasoning_tokens: field_int(obj, "reasoning_tokens").unwrap_or(0),
    total_tokens: field_int(obj, "total_tokens").unwrap_or(0),
    cost_total: match obj.get("cost_total") {
      Some(Number(value, ..)) => value
      _ => 0.0
    },
  })
}

///|
/// 一条消息 → JSON。`role` 与 `Message::role()` 同一套拼写。
pub fn encode_message(message : @message.Message) -> Json {
  match message {
    @message.UserMsg(part) =>
      jobj([
        ("role", jstr("user")),
        ("content", encode_contents(part.content)),
        ("timestamp", jint64(part.timestamp)),
        // 压缩摘要的结构标记：回放时靠它认回那条摘要（不靠内容猜）。
        ("compaction_summary", jbool(part.compaction_summary)),
        ("tokens_before", jint(part.tokens_before)),
      ])
    @message.AssistantMsg(part) =>
      jobj([
        ("role", jstr("assistant")),
        ("content", encode_contents(part.content)),
        ("stop_reason", jstr(part.stop_reason)),
        ("error_message", optional_string(part.error_message)),
        ("usage", encode_usage(part.usage)),
        ("timestamp", jint64(part.timestamp)),
      ])
    @message.ToolResultMsg(part) =>
      jobj([
        ("role", jstr("toolResult")),
        ("tool_call_id", jstr(part.tool_call_id)),
        ("tool_name", jstr(part.tool_name)),
        ("content", encode_contents(part.content)),
        ("is_error", jbool(part.is_error)),
        ("timestamp", jint64(part.timestamp)),
      ])
    @message.SystemMsg(part) => {
      let sections : Array[Json] = []
      for section in part.sections {
        let (key, value) = section
        sections.push(jarr([jstr(key), jstr(value)]))
      }
      jobj([
        ("role", jstr(part.role)),
        ("content", jstr(part.content)),
        ("sections", jarr(sections)),
        ("source", optional_string(part.source)),
        ("timestamp", jint64(part.timestamp)),
      ])
    }
  }
}

///|
/// JSON → 一条消息。`role` 不认识时返回 None（坏行跳过）。
pub fn decode_message(json : Json) -> @message.Message? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  let timestamp = field_int64(obj, "timestamp").unwrap_or(0L)
  match field_string_or(obj, "role", "") {
    "user" =>
      Some(
        @message.UserMsg({
          content: decode_contents(obj, "content"),
          timestamp,
          compaction_summary: field_bool(obj, "compaction_summary").unwrap_or(
            false,
          ),
          tokens_before: field_int(obj, "tokens_before").unwrap_or(0),
        }),
      )
    "assistant" =>
      Some(
        @message.AssistantMsg({
          content: decode_contents(obj, "content"),
          stop_reason: field_string_or(obj, "stop_reason", ""),
          error_message: field_string(obj, "error_message"),
          usage: decode_usage(obj_field(obj, "usage")),
          timestamp,
        }),
      )
    "toolResult" =>
      Some(
        @message.ToolResultMsg({
          tool_call_id: field_string_or(obj, "tool_call_id", ""),
          tool_name: field_string_or(obj, "tool_name", ""),
          content: decode_contents(obj, "content"),
          is_error: field_bool(obj, "is_error").unwrap_or(false),
          timestamp,
        }),
      )
    "system" | "developer" => {
      let sections : Array[(String, String)] = []
      match field_array(obj, "sections") {
        Some(items) =>
          for item in items {
            match item {
              Array(pair) =>
                if pair.length() >= 2 {
                  match (pair[0], pair[1]) {
                    (String(key), String(value)) => sections.push((key, value))
                    _ => ()
                  }
                }
              _ => ()
            }
          }
        None => ()
      }
      Some(
        @message.SystemMsg({
          role: field_string_or(obj, "role", "system"),
          content: field_string_or(obj, "content", ""),
          sections,
          source: field_string(obj, "source"),
          timestamp,
        }),
      )
    }
    _ => None
  }
}

// ─── 压缩记录 ────────────────────────────────────────────────────────────────

///|
/// 一次压缩后的**整份** messages（`op: "compact"`）。
///
/// 为什么要单独一种记录：`message` 记录是**增量**的（按条数游标追加），而压缩
/// 是「整段换掉」—— 增量表达不了。回放时遇到 `compact` 就重置 messages，
/// 之后的 `message` 记录再从它后面长出来。
pub fn encode_compaction(
  messages : Array[@message.Message],
  usage : @message.Usage?,
) -> Json {
  let items : Array[Json] = []
  for message in messages {
    items.push(encode_message(message))
  }
  jobj([
    ("op", jstr("compact")),
    ("messages", jarr(items)),
    // 摘要那一次调用的用量（修前文件没有）：回放时计进会话累计。
    ("usage", encode_usage(usage)),
  ])
}

///|
/// `compact` 记录里的摘要调用用量。旧记录没有这个键 → None。
pub fn compaction_usage(json : Json) -> @message.Usage? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  if field_string_or(obj, "op", "") != "compact" {
    return None
  }
  decode_usage(obj_field(obj, "usage"))
}

///|
/// `compact` 记录 → 整份新历史。
pub fn decode_compaction(json : Json) -> Array[@message.Message]? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  if field_string_or(obj, "op", "") != "compact" {
    return None
  }
  let messages : Array[@message.Message] = []
  match field_array(obj, "messages") {
    Some(items) =>
      for item in items {
        match decode_message(item) {
          Some(message) => messages.push(message)
          None => ()
        }
      }
    None => ()
  }
  Some(messages)
}

// ─── 轨迹节点 ────────────────────────────────────────────────────────────────

///|
fn encode_meta(meta : Array[(String, String)]) -> Json {
  let items : Array[Json] = []
  for entry in meta {
    let (key, value) = entry
    items.push(jarr([jstr(key), jstr(value)]))
  }
  jarr(items)
}

///|
fn decode_meta(obj : Map[String, Json]) -> Array[(String, String)] {
  let meta : Array[(String, String)] = []
  match field_array(obj, "meta") {
    Some(items) =>
      for item in items {
        match item {
          Array(pair) =>
            if pair.length() >= 2 {
              match (pair[0], pair[1]) {
                (String(key), String(value)) => meta.push((key, value))
                _ => ()
              }
            }
          _ => ()
        }
      }
    None => ()
  }
  meta
}

///|
/// 一个轨迹节点的**完整**字段（`add` 记录用）。
pub fn encode_node(node : @trace.TraceNode) -> Json {
  let message = match node.message {
    Some(message) => encode_message(message)
    None => Json::null()
  }
  let ended_at = match node.ended_at {
    Some(value) => jint64(value)
    None => Json::null()
  }
  let parent_id = match node.parent_id {
    Some(value) => jstr(value)
    None => Json::null()
  }
  let detail = optional_string(node.detail)
  jobj([
    ("id", jstr(node.id)),
    ("parent_id", parent_id),
    ("kind", jstr(node.kind.name())),
    ("status", jstr(node.status.name())),
    ("label", jstr(node.label)),
    ("detail", detail),
    ("meta", encode_meta(node.meta)),
    ("message", message),
    ("created_at", jint64(node.created_at)),
    ("ended_at", ended_at),
  ])
}

///|
/// JSON → 轨迹节点。`seq` 来自 `add` 记录（不是节点字段），只用于推 `next_seq`。
pub fn decode_node(json : Json) -> @trace.TraceNode? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  let kind = match
    @trace.TraceNodeKind::from_name(field_string_or(obj, "kind", "")) {
    Some(kind) => kind
    None => return None
  }
  let status = match
    @trace.TraceNodeStatus::from_name(field_string_or(obj, "status", "")) {
    Some(status) => status
    None => return None
  }
  let message = match obj_field(obj, "message") {
    Object(_) => decode_message(obj_field(obj, "message"))
    _ => None
  }
  let id = field_string_or(obj, "id", "")
  if id.is_empty() {
    return None
  }
  Some({
    id,
    parent_id: field_string(obj, "parent_id"),
    kind,
    status,
    label: field_string_or(obj, "label", ""),
    detail: field_string(obj, "detail"),
    meta: decode_meta(obj),
    message,
    created_at: field_int64(obj, "created_at").unwrap_or(0L),
    ended_at: field_int64(obj, "ended_at"),
  })
}

// ─── 装载段 ──────────────────────────────────────────────────────────────────

///|
fn encode_tools(tools : Array[@action.PromptToolDefinition]) -> Json {
  let items : Array[Json] = []
  for tool in tools {
    items.push(
      jobj([
        ("name", jstr(tool.name)),
        ("description", jstr(tool.description)),
        ("parameters", jstr(tool.parameters)),
      ]),
    )
  }
  jarr(items)
}

///|
fn decode_tools(obj : Map[String, Json]) -> Array[@action.PromptToolDefinition] {
  let tools : Array[@action.PromptToolDefinition] = []
  match field_array(obj, "tools") {
    Some(items) =>
      for item in items {
        match item {
          Object(tool) => {
            // `parameters` 正常是 JSON 文本；旧文件可能存成对象，兼容一下。
            let parameters = match tool.get("parameters") {
              Some(String(text)) => text
              Some(Object(_)) => obj_field(tool, "parameters").stringify()
              _ => ""
            }
            tools.push({
              name: field_string_or(tool, "name", ""),
              description: field_string_or(tool, "description", ""),
              parameters,
            })
          }
          _ => ()
        }
      }
    None => ()
  }
  tools
}

///|
/// 工具集变更记录（会话中途 `tools.changed`）。
pub fn encode_tools_changed(
  tools : Array[@action.PromptToolDefinition],
) -> Json {
  jobj([("op", jstr("tools.changed")), ("tools", encode_tools(tools))])
}

///|
pub fn decode_tools_changed(
  json : Json,
) -> Array[@action.PromptToolDefinition]? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  if field_string_or(obj, "op", "") != "tools.changed" {
    return None
  }
  Some(decode_tools(obj))
}

///|
/// prompt 装载记录。
pub fn encode_prompt_init(prompt : @state.PromptState) -> Json {
  jobj([
    ("op", jstr("prompt.init")),
    ("system_prompt", jstr(prompt.system_prompt)),
    ("tools", encode_tools(prompt.tools)),
  ])
}

///|
pub fn decode_prompt_init(json : Json) -> @action.PromptInitData? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  if field_string_or(obj, "op", "") != "prompt.init" {
    return None
  }
  Some({
    system_prompt: field_string_or(obj, "system_prompt", ""),
    tools: decode_tools(obj),
  })
}

///|
fn encode_capabilities(capabilities : @action.ModelCapabilities) -> Json {
  jobj([
    ("mid_convo_system_messages", jbool(capabilities.mid_convo_system_messages)),
    ("mid_convo_tool_additions", jbool(capabilities.mid_convo_tool_additions)),
    ("developer_role", jbool(capabilities.developer_role)),
  ])
}

///|
fn decode_capabilities(obj : Map[String, Json]) -> @action.ModelCapabilities {
  {
    mid_convo_system_messages: field_bool(obj, "mid_convo_system_messages").unwrap_or(
      false,
    ),
    mid_convo_tool_additions: field_bool(obj, "mid_convo_tool_additions").unwrap_or(
      false,
    ),
    developer_role: field_bool(obj, "developer_role").unwrap_or(false),
  }
}

///|
/// model 装载记录。
pub fn encode_model_init(model : @state.ModelState) -> Json {
  jobj([
    ("op", jstr("model.init")),
    ("provider", jstr(model.provider)),
    ("model_id", jstr(model.model_id)),
    ("thinking_level", jstr(model.thinking_level)),
    ("reasoning", jbool(model.reasoning)),
    ("capabilities", encode_capabilities(model.capabilities)),
    ("context_window", jint(model.context_window)),
  ])
}

///|
pub fn decode_model_init(json : Json) -> @action.ModelSpec? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  if field_string_or(obj, "op", "") != "model.init" {
    return None
  }
  let capabilities = match field_object(obj, "capabilities") {
    Some(capabilities) => decode_capabilities(capabilities)
    None => @action.no_capabilities
  }
  Some({
    provider: field_string_or(obj, "provider", ""),
    model_id: field_string_or(obj, "model_id", ""),
    thinking_level: field_string_or(obj, "thinking_level", "off"),
    reasoning: field_bool(obj, "reasoning").unwrap_or(false),
    capabilities,
    context_window: field_int(obj, "context_window").unwrap_or(0),
  })
}

// ─── 严格解码（patch 输入专用） ────────────────────────────────────────────────
//
// 回放走宽松口径（坏行跳过）；patch 是「先验证后落盘」的入口，必须严格：
// 未知 content type、空 content、非字符串 arguments、空 tool_call_id 都要拒。

///|
/// content 数组里每个 text / thinking 块的 text、image 块的 url 是否都是
/// 非空字符串（按**位置**逐块查，与 json_tool_calls_valid 同形）。宽松
/// 解码把它们静默置空串 —— 缺字段的块是坏块：`delete /content/0/text`
/// 会成功并留下空文本块，与「严格解码」的承诺相悖（规划 §4.6.3）。
fn json_blocks_fields_valid(items : Array[Json]) -> Bool {
  for item in items {
    match item {
      Object(block) => {
        let kind = field_string_or(block, "type", "")
        if kind == "text" || kind == "thinking" {
          let text_ok = match field_string(block, "text") {
            Some(text) => !text.is_empty()
            None => false
          }
          if !text_ok {
            return false
          }
        } else if kind == "image" {
          let url_ok = match field_string(block, "url") {
            Some(url) => !url.is_empty()
            None => false
          }
          if !url_ok {
            return false
          }
        }
      }
      _ => ()
    }
  }
  true
}

///|
/// content 数组的严格版：任何块无法识别返回 None（宽松版会静默跳过 —— m-3）；
/// text / thinking 块的 text、image 块的 url 缺失或为空串也返回 None
/// （宽松版把它们静默解成空串 —— 规划 §4.6.3 补的既有缺口）。
fn decode_contents_strict(
  obj : Map[String, Json],
  key : String,
) -> Array[@message.Content]? {
  match field_array(obj, key) {
    Some(items) => {
      let out : Array[@message.Content] = []
      for item in items {
        match decode_content(item) {
          Some(content) => out.push(content)
          None => return None
        }
      }
      if !json_blocks_fields_valid(items) {
        return None
      }
      Some(out)
    }
    None => Some([])
  }
}

///|
/// JSON → 一条消息（严格口径）。与 `decode_message` 的差异：
/// - 任一 content 块无法识别 → None（m-3：静默丢块会写出空消息）；
/// - user / assistant / toolResult 的 content 不允许为空；
/// - tool_call 的 id / name / arguments 必须是非空字符串（m-8：宽松版把
///   非字符串 arguments 静默置 ""）；
/// - toolResult 的 tool_call_id 必须非空（宽松版置 "" 后只会以「悬空」报错，
///   文案不指向真正原因）。
pub fn decode_message_strict(json : Json) -> @message.Message? {
  let obj = match json {
    Object(obj) => obj
    _ => return None
  }
  let timestamp = field_int64(obj, "timestamp").unwrap_or(0L)
  match field_string_or(obj, "role", "") {
    "user" => {
      let content = decode_contents_strict(obj, "content")
      match content {
        Some(content) =>
          if content.is_empty() {
            None
          } else {
            Some(
              @message.UserMsg({
                content,
                timestamp,
                compaction_summary: field_bool(obj, "compaction_summary")
                .unwrap_or(false),
                tokens_before: field_int(obj, "tokens_before").unwrap_or(0),
              }),
            )
          }
        None => None
      }
    }
    "assistant" => {
      let content = decode_contents_strict(obj, "content")
      match content {
        Some(content) => {
          if content.is_empty() {
            return None
          }
          // tool_call 块严格检查：id / name / arguments 都必须是非空字符串（宽松版
          // 在 decode_content 里把缺失或非字符串的字段静默置空串）。按位置查原始
          // JSON，不按 id 匹配（m-7：同 id 两块只查第一块会漏）。
          if !json_tool_calls_valid(obj) {
            return None
          }
          Some(
            @message.AssistantMsg({
              content,
              stop_reason: field_string_or(obj, "stop_reason", ""),
              error_message: field_string(obj, "error_message"),
              usage: decode_usage(obj_field(obj, "usage")),
              timestamp,
            }),
          )
        }
        None => None
      }
    }
    "toolResult" => {
      let tool_call_id = field_string(obj, "tool_call_id")
      match tool_call_id {
        Some(id) =>
          if id.is_empty() {
            None
          } else {
            let content = decode_contents_strict(obj, "content")
            match content {
              Some(content) =>
                if content.is_empty() {
                  None
                } else {
                  Some(
                    @message.ToolResultMsg({
                      tool_call_id: id,
                      tool_name: field_string_or(obj, "tool_name", ""),
                      content,
                      is_error: field_bool(obj, "is_error").unwrap_or(false),
                      timestamp,
                    }),
                  )
                }
              None => None
            }
          }
        None => None
      }
    }
    "system" | "developer" => {
      // 严格口径（R5-m4 / R6-m3）：不回落宽松分支。content 规范形状是字符串；
      // 给了数组时只接受 text 块 —— tool_call / image / thinking 等非文本块
      // 字符串化进 content 是失真（SystemMsg.content 是 String，拼出
      // 「[调用 foo]」这种伪内容）；既非字符串也非数组（42 / null / 对象）
      // 整条拒绝 —— 若走 decode_contents_strict 的缺省 Some([]) 会当成空串
      // 放行。缺失时为空串，与宽松语义一致（system 允许空内容）。
      let content = match field_string(obj, "content") {
        Some(text) => text
        None =>
          match obj.get("content") {
            // 键不存在：空串（与宽松语义一致，system 允许空内容）。
            None => ""
            Some(Array(items)) => {
              let blocks : Array[@message.Content] = []
              for item in items {
                match decode_content(item) {
                  Some(@message.Text(text)) =>
                    blocks.push(@message.Text(text))
                  _ => return None
                }
              }
              @message.contents_text(blocks)
            }
            // 键存在但既非字符串也非数组（42 / null / 对象）：拒绝。
            Some(_) => return None
          }
      }
      let sections : Array[(String, String)] = []
      match field_array(obj, "sections") {
        Some(items) =>
          for item in items {
            match item {
              Array(pair) =>
                if pair.length() >= 2 {
                  match (pair[0], pair[1]) {
                    (String(key), String(value)) => sections.push((key, value))
                    _ => ()
                  }
                }
              _ => ()
            }
          }
        None => ()
      }
      Some(
        @message.SystemMsg({
          role: field_string_or(obj, "role", "system"),
          content,
          sections,
          source: field_string(obj, "source"),
          timestamp,
        }),
      )
    }
    _ => None
  }
}

///|
/// content 数组里每个 tool_call 块，其 id / name / arguments 是否都是非空字符串
/// （按**位置**逐块查，不按 id 匹配 —— id 本身可能是空的或重复的）。
fn json_tool_calls_valid(obj : Map[String, Json]) -> Bool {
  match field_array(obj, "content") {
    Some(items) =>
      for item in items {
        match item {
          Object(block) =>
            if field_string_or(block, "type", "") == "tool_call" {
              let id_ok = match field_string(block, "id") {
                Some(id) => !id.is_empty()
                None => false
              }
              let name_ok = match field_string(block, "name") {
                Some(name) => !name.is_empty()
                None => false
              }
              let arguments_ok = match field_string(block, "arguments") {
                Some(arguments) => !arguments.is_empty()
                None => false
              }
              if !(id_ok && name_ok && arguments_ok) {
                return false
              }
            }
          _ => ()
        }
      }
    None => ()
  }
  true
}
