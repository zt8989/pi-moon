// 轨迹 JSON（阶段 3「对话 / 轨迹」标签页的数据源）。
//
// 只依赖 @trace / @message / 字符串处理：js + native 共编，wbtest 直测。
// HTTP 侧（webpage_server.mbt）只负责路由与状态码，序列化全在这里：
//
//   GET /api/sessions/{id}/trace?detail=<n>   → web_trace_json（列表，detail 截断）
//   GET /api/sessions/{id}/trace/node/{nid}   → web_trace_node_json（单节点全文）
//
// detail 截断口径（owner 拍板）：默认 200 字；detail_max < 0 = 不截断（全文
// 接口专用）；detail_max == 0 = 连 detail 字段都不下发（?detail=0 的验收）。

///|
/// detail 截断：前 max 字 + 是否还有更多。max < 0 按 0 处理（与 web_trace_node_json
/// 的「<0 = 全文」约定不冲突——截断入口只收非负值，负值在调用方先行分流）。
fn web_head(text : String, max : Int) -> (String, Bool) {
  let limit = if max < 0 { 0 } else { max }
  if text.length() <= limit {
    (text, false)
  } else {
    (text[0:limit].to_owned(), true)
  }
}

///|
/// 查询串整数参数：path 是请求行原样（含 ?query），取不到 / 非纯数字 → default。
/// 纯函数，wbtest 直测。
fn web_query_int(path : String, key : String, default : Int) -> Int {
  let start = match path.find("?") {
    Some(at) => at + 1
    None => return default
  }
  let query = path[start:].to_owned()
  let prefix = key + "="
  for piece in query.split("&") {
    let piece = piece.trim(chars=" \t").to_owned()
    if piece.has_prefix(prefix) {
      return web_int_of(piece[prefix.length():].to_owned(), default)
    }
  }
  default
}

///|
/// 十进制正整数（不带符号）；坏值 / 空值回 default；溢出封顶 1_0000_0000。
fn web_int_of(text : String, default : Int) -> Int {
  let text = text.trim(chars=" \t").to_owned()
  if text.is_empty() {
    return default
  }
  let mut value = 0
  for ch in text {
    let digit = ch.to_int() - 48
    if digit < 0 || digit > 9 {
      return default
    }
    value = value * 10 + digit
    if value > 100_000_000 {
      return 100_000_000
    }
  }
  value
}

///|
/// 节点的粗分类名（kind_name）：前端按它选图标 / 配色，免得对 kind 字符串做
/// 前缀猜测。canonical kind（turn.start 等）照旧在 kind 字段。
fn web_trace_kind_name(kind : @trace.TraceNodeKind) -> String {
  match kind {
    @trace.User => "user"
    @trace.TurnStart | @trace.TurnEnd => "turn"
    @trace.StepStart | @trace.StepEnd => "step"
    @trace.LlmResult => "llm"
    @trace.ToolCallNode => "tool_call"
    @trace.ToolResultNode => "tool_result"
    @trace.ErrorNode => "error"
    @trace.StopNode => "stop"
    @trace.CompactNode => "compact"
    @trace.PromptBase
    | @trace.PromptTools
    | @trace.PromptSegment
    | @trace.PromptSkills => "context"
    @trace.ModelInit | @trace.ModelChanged => "model"
    @trace.ExtensionEvent => "extension"
  }
}

///|
/// 单节点 JSON。detail_max：<0 = 全文不截断（node/{nid} 接口）；0 = 不下发
/// detail / has_more 字段；>0 = 截到该字数并带 has_more。node.detail 缺失时
/// 同样不下发这两个字段。message_head 只有在节点带消息时才有（前 200 字）。
fn web_trace_node_json(
  node : @trace.TraceNode,
  detail_max : Int,
) -> String {
  let buf = StringBuilder()
  buf.write_string("{\"id\":")
  buf.write_string(web_q(node.id))
  buf.write_string(",\"parent_id\":")
  buf.write_string(match node.parent_id {
    Some(parent) => web_q(parent)
    None => "null"
  })
  buf.write_string(",\"kind\":")
  buf.write_string(web_q(node.kind.name()))
  buf.write_string(",\"kind_name\":")
  buf.write_string(web_q(web_trace_kind_name(node.kind)))
  buf.write_string(",\"status\":")
  buf.write_string(web_q(node.status.name()))
  buf.write_string(",\"label\":")
  buf.write_string(web_q(node.label))
  // detail：有内容才下发；截断口径见文件头注释。
  match node.detail {
    Some(detail) =>
      if detail_max < 0 {
        buf.write_string(",\"detail\":")
        buf.write_string(web_q(detail))
        buf.write_string(",\"has_more\":false")
      } else if detail_max > 0 {
        let (head, has_more) = web_head(detail, detail_max)
        buf.write_string(",\"detail\":")
        buf.write_string(web_q(head))
        buf.write_string(",\"has_more\":")
        buf.write_string(if has_more { "true" } else { "false" })
      } else {
        // detail_max == 0：不给 detail 也不给 has_more（?detail=0 口径）。
        ()
      }
    None => ()
  }
  buf.write_string(",\"meta\":{")
  for i, pair in node.meta {
    let (key, value) = pair
    if i > 0 {
      buf.write_string(",")
    }
    buf.write_string(web_q(key))
    buf.write_string(":")
    buf.write_string(web_q(value))
  }
  buf.write_string("}")
  buf.write_string(",\"created_at\":")
  buf.write_string(node.created_at.to_string())
  buf.write_string(",\"ended_at\":")
  buf.write_string(match node.ended_at {
    Some(ended) => ended.to_string()
    None => "null"
  })
  buf.write_string(",\"duration_ms\":")
  buf.write_string(match node.ended_at {
    Some(ended) => (ended - node.created_at).to_string()
    None => "null"
  })
  buf.write_string(",\"has_message\":")
  buf.write_string(if node.message is Some(_) { "true" } else { "false" })
  match node.message {
    Some(message) => {
      let (head, _) = web_head(message.text(), 200)
      buf.write_string(",\"message_head\":")
      buf.write_string(web_q(head))
    }
    None => ()
  }
  buf.write_string("}")
  buf.to_string()
}

///|
/// 整棵轨迹 JSON（GET /api/sessions/{id}/trace 的响应体）。stats 照
/// @trace.trace_stats 的口径（数开口：回合在跑就已算上），不下发 retries
///（页面用不到，少一个字段少一分耦合）。
fn web_trace_json(tree : @trace.TraceTree, detail_max : Int) -> String {
  let stats = @trace.trace_stats(tree)
  let buf = StringBuilder()
  buf.write_string("{\"session_id\":")
  buf.write_string(web_q(tree.session_id))
  buf.write_string(",\"tip_id\":")
  buf.write_string(match tree.tip_id {
    Some(tip) => web_q(tip)
    None => "null"
  })
  buf.write_string(",\"next_seq\":")
  buf.write_string(tree.next_seq.to_string())
  buf.write_string(",\"stats\":{\"turns\":")
  buf.write_string(stats.turns.to_string())
  buf.write_string(",\"steps\":")
  buf.write_string(stats.steps.to_string())
  buf.write_string(",\"tool_calls\":")
  buf.write_string(stats.tool_calls.to_string())
  buf.write_string(",\"errors\":")
  buf.write_string(stats.errors.to_string())
  buf.write_string(",\"duration_ms\":")
  buf.write_string(stats.duration_ms.to_string())
  buf.write_string("},\"nodes\":[")
  for i, id in tree.order {
    match tree.nodes.get(id) {
      Some(node) => {
        if i > 0 {
          buf.write_string(",")
        }
        buf.write_string(web_trace_node_json(node, detail_max))
      }
      None => ()
    }
  }
  buf.write_string("]}")
  buf.to_string()
}
