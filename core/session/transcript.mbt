// transcript：会话事实来源文件（sessions/ 下的会话 JSONL）→ 中间态 JSON。
//
// `session get` 把 JSONL 回放成 transcript：一个条目数组，每条带 `ref`
// 指回原始文件的具体行 —— 它**不是**最终交给 LLM 的请求体，而是中间态：
// `session patch` 以 ref 定位原始记录，往文件追加投影（`project` 记录），
// 回放时投影覆盖原记录，这才得到交给 LLM 的 messages。
//
// 两条铁律：
//
// 1. **append-only**：任何修改都不重写历史行，只往文件尾部追加投影；
// 2. **先验证后落盘**：patch 在内存里模拟「追加后的整份回放 + 完整性校验」，
//    校验不过就一个字节都不写。校验只对 patch **引入的增量**负责：文件里
//    本来就有的悬空 call（多工具批次中途 flush、崩溃残留）不拦新 patch。

///|
/// 回放一份事实来源文件成 transcript（含投影应用）。
///
/// 找不到文件返回 None；坏行 / 无效投影照回放口径跳过（宽松）。
pub async fn read_transcript(path : String) -> TranscriptFile? {
  let exists = @sys.exists(path) catch { _ => false }
  if !exists {
    return None
  }
  let text = @sys.read_text_lossy(path) catch { _ => return None }
  let id = session_id_from_path(path)
  // 轻量回放（规划 §5.9）：transcript 只要消息条目 / 投影 / model.init，
  // 轨迹行与装载段不解码。
  let acc = replay_for_transcript(text, id)
  let entries = apply_projects(acc)
  Some({
    path,
    session_id: match acc.header_id {
      Some(id) => id
      None => id
    },
    model: acc.model,
    entries,
    line_count: count_lines(text),
    text,
  })
}

///|
/// 文件的实际行数（末尾换行不算空行；空文件为 0）。
fn count_lines(text : String) -> Int {
  if text.is_empty() {
    return 0
  }
  let count = text.split("\n").count()
  if text.has_suffix("\n") {
    count - 1
  } else {
    count
  }
}

///|
/// transcript（中间态）。
pub(all) struct TranscriptFile {
  /// 事实来源文件的路径。
  path : String
  session_id : String
  /// 最近一次 model.init（可能没有）。
  model : @action.ModelSpec?
  /// 投影应用后的条目（含被投影删除的 —— 引用保留，标 `deleted`）。
  entries : Array[TranscriptEntry]
  /// 文件实际行数（追加投影的第一行就是 line_count + 1）。
  line_count : Int
  /// 文件原文（apply_patch 模拟用，避免二次读取的 TOCTOU 窗口，m-4）。
  text : String
}

///|
/// transcript 的一个条目 → JSON（ref / projected_by / deleted / message）。
/// 独立拆出：session get 的过滤与输出拼接都以「逐条 stringify」为中间表示
/// （规划 §3.4），不再从整份 JSON 里取。
pub fn transcript_entry_json(entry : TranscriptEntry) -> Json {
  let projected : Array[Json] = []
  for line in entry.projected_by {
    projected.push(jint(line))
  }
  jobj([
    ("ref", jobj([
      ("line", jint(entry.ref.line)),
      ("op", jstr(entry.ref.op)),
      ("index", jint(entry.ref.index)),
    ])),
    ("projected_by", jarr(projected)),
    ("deleted", jbool(entry.deleted)),
    ("message", encode_message(entry.message)),
  ])
}

///|
/// transcript 顶层键序共用的 model 字段（None → null）。
fn transcript_model_json(model : @action.ModelSpec?) -> Json {
  match model {
    Some(model) =>
      jobj([
        ("provider", jstr(model.provider)),
        ("model", jstr(model.model_id)),
        ("thinking", jstr(model.thinking_level)),
      ])
    None => Json::null()
  }
}

///|
/// transcript（中间态）→ JSON。每条带 `ref`（指回 JSONL 行），投影痕迹
/// （`projected_by` / `deleted`）一并给出 —— 覆盖发生在哪一目了然。
pub fn transcript_json(file : TranscriptFile) -> Json {
  let items : Array[Json] = []
  for entry in file.entries {
    items.push(transcript_entry_json(entry))
  }
  jobj([
    ("session", jstr(file.session_id)),
    // 会话文件路径（就是 PI_MOON_SESSION 指的那份；键名从 trace 改成 file ——
    // 存储层最后一处 trace 命名，R4 m-6）。
    ("file", jstr(file.path)),
    ("model", transcript_model_json(file.model)),
    ("entries", jarr(items)),
  ])
}

///|
/// 最终输出拼接：`entry_lines` 是每条条目逐个 stringify 好的 JSON 文本。
/// 无过滤时直接拼（不再把 Json 重新序列化一遍）；有过滤时对解析后的结果
/// 也走同一个顶层形状。键序与 `transcript_json` 一致
/// （session, file, model, entries），输出逐字节相同 —— golden 用例锁定。
pub fn transcript_output(
  file : TranscriptFile,
  entry_lines : Array[String],
) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"session\":")
  sb.write_string(jstr(file.session_id).stringify())
  sb.write_string(",\"file\":")
  sb.write_string(jstr(file.path).stringify())
  sb.write_string(",\"model\":")
  sb.write_string(transcript_model_json(file.model).stringify())
  sb.write_string(",\"entries\":[")
  for index, line in entry_lines {
    if index > 0 {
      sb.write_string(",")
    }
    sb.write_string(line)
  }
  sb.write_string("]}")
  sb.to_string()
}

// ─── 完整性校验 ────────────────────────────────────────────────────────────────

///|
/// 校验 transcript 能不能安全交给 LLM。
///
/// 规则（严格口径）：
///
/// 1. 至少剩一条未删除的消息；
/// 2. 每条消息都能「编码 → 解码」无损往返（JSON 结构完整）；
/// 3. `toolResult` 的 `tool_call_id` 必须能在它**之前**的 assistant 消息里找到；
/// 4. assistant 的每个 tool call 必须在**之后**有同 id 的 `toolResult` 接住。
///
/// 返回错误清单；空数组 = 通过。注意：错误是**全量**的 —— 文件里本来就有的
/// 悬空 call 也会报出来；patch 是否该拒，由 `apply_patch` 用基线做差判断。
pub fn validate_entries(entries : Array[TranscriptEntry]) -> Array[String] {
  let errors : Array[String] = []
  let mut live = 0
  // assistant 消息里出现过的 tool call id（按出现顺序）。
  let open_calls : Array[String] = []
  for index in 0..<entries.length() {
    let entry = entries[index]
    if entry.deleted {
      continue
    }
    live = live + 1
    let where_line = "line " + entry.ref.line.to_string() + ": "
    // 规则 2：无损往返。
    let round = match
      decode_message(encode_message(entry.message)) {
      Some(_) => true
      None => false
    }
    if !round {
      errors.push(where_line + "消息无法无损往返（JSON 结构不完整）")
    }
    match entry.message {
      @message.AssistantMsg(part) =>
        for call in part.tool_calls() {
          open_calls.push(call.id)
        }
      @message.ToolResultMsg(part) => {
        // 规则 3：结果必须接在调用后面。
        let mut found_at = -1
        for at in 0..<open_calls.length() {
          if open_calls[at] == part.tool_call_id {
            found_at = at
            break
          }
        }
        if found_at < 0 {
          errors.push(
            where_line +
            "toolResult 的 tool_call_id=" +
            part.tool_call_id +
            " 在此之前没有对应的 tool call",
          )
        } else {
          // 这个调用已被接住，从「未闭合」清单里拿掉。
          let _ = open_calls.remove(found_at)
        }
      }
      _ => ()
    }
  }
  if live == 0 {
    errors.push("投影之后没有剩下的消息（全部被删）")
  }
  // 规则 4：调用不能悬着。
  for call_id in open_calls {
    errors.push("assistant 的 tool call id=" + call_id + " 没有对应的 toolResult")
  }
  errors
}

///|
/// 多重集做差：after 里的错误，减去 before 里已经存在的（按出现次数计）。
/// 剩下的才是 patch 引入的增量 —— 存量问题不拦新 patch，但 patch 让存量
/// 恶化（多出一条错误）照样拒。
fn new_errors_only(
  after : Array[String],
  before : Array[String],
) -> Array[String] {
  let remaining = before.copy()
  let out : Array[String] = []
  for error in after {
    let mut at = -1
    for index in 0..<remaining.length() {
      if remaining[index] == error {
        at = index
        break
      }
    }
    if at >= 0 {
      let _ = remaining.remove(at)
    } else {
      out.push(error)
    }
  }
  out
}

// ─── patch ───────────────────────────────────────────────────────────────────────

///|
/// patch 的结果。
pub(all) struct PatchOutcome {
  /// 是否成功（校验全过、盘上内容与模拟一致）。
  ok : Bool
  /// 是否已经写了文件。ok=false 且 written=true 说明落盘后重读校验失败
  /// （罕见：磁盘 / 并发）—— **不要盲目重试**，先 session get 看现状。
  written : Bool
  errors : Array[String]
  /// 成功（或落盘后失败）时：第一条新投影记录所在的行号。
  line : Int?
  entry_count : Int?
  message_count : Int?
}

///|
fn patch_outcome_failed(
  errors : Array[String],
  written? : Bool = false,
  line? : Int? = None,
) -> PatchOutcome {
  {
    ok: false,
    written,
    errors,
    line,
    entry_count: None,
    message_count: None,
  }
}

///|
/// 一条 patch 操作。target 按 `{line, op, index}` 三元组定位：line 必填，
/// op / index 可选但给了就必须匹配（compact 一行多条时 index 是唯一消歧手段）。
/// 带 `target_path`（JSON Pointer，相对锚定消息）时是字段级 op：resolve_field_ops
/// 会把它解析成整条 replace（action 改写为 "replace"，field_action 保留原词
/// 供 field 审计字段用）；不带 path 时是一切照旧的消息级操作。
pub(all) struct PatchOp {
  target_line : Int
  target_op : String
  target_index : Int
  action : String
  message : @message.Message?
  /// 字段级寻址的原样 path；"" = 不带 path（消息级操作）。
  target_path : String
  /// 字段级动作原词（replace | delete | insert_after）；消息级 = action。
  field_action : String
  /// 字段级 replace / insert_after 的载荷；delete 与消息级为 None。
  value : Json?
  by : String
  reason : String
}

///|
/// 解析 patch 请求。接受两种形状（字段同单条）：
///
/// ```json
/// {"target":{"line":12,"op":"message","index":0},
///  "action":"replace"|"delete"|"insert_after",
///  "message":{...}, "by":"agent", "reason":"…"}
/// {"ops":[{...}, {...}], "by":"agent", "reason":"…"}
/// ```
///
/// `ops` 数组整体模拟、整体校验、一次追加 —— 用于原子地删掉一对
/// tool call / toolResult 之类的组合操作。
fn parse_patch_ops(json : Json) -> (Array[PatchOp], Array[String]) {
  let errors : Array[String] = []
  let obj = match json {
    Object(obj) => obj
    _ => {
      errors.push("patch 必须是 JSON 对象")
      return ([], errors)
    }
  }
  let fallback_by = field_string_or(obj, "by", "agent")
  let fallback_reason = field_string_or(obj, "reason", "")
  // target/action 与 ops 同时给出是歧义写法，明确报错而不是静默只看一边。
  let has_ops = field_array(obj, "ops") is Some(_)
  let has_single = !(field_string_or(obj, "action", "").is_empty())
  if has_ops && has_single {
    errors.push("ops 数组与顶层 target/action 不能同时给出（二选一）")
    return ([], errors)
  }
  let items : Array[Json] = match field_array(obj, "ops") {
    Some(items) => items
    None => [json]
  }
  let ops : Array[PatchOp] = []
  let mut op_at = -1
  for item in items {
    op_at = op_at + 1
    // 多条 op 出错时能定位到第几条。
    let where_op = if items.length() > 1 { "ops[" + op_at.to_string() + "]: " } else { "" }
    let item_obj = match item {
      Object(item_obj) => Some(item_obj)
      _ => {
        errors.push(where_op + "必须是 JSON 对象")
        continue
      }
    }
    let obj = match item_obj {
      Some(obj) => obj
      None => continue
    }
    let target = field_object(obj, "target")
    let target_line = match target {
      Some(target) => field_line_int(target, "line")
      None => -1
    }
    let target_op = match target {
      Some(target) => field_string_or(target, "op", "")
      None => ""
    }
    let target_index = match target {
      Some(target) => field_line_int(target, "index")
      None => -1
    }
    if target_line <= 0 {
      errors.push(where_op + "target.line 缺失或非法（必须是事实来源文件里的 1-based 行号）")
      continue
    }
    let action = field_string_or(obj, "action", "")
    if action != "replace" && action != "delete" && action != "insert_after" {
      errors.push(
        where_op + "action 必须是 replace | delete | insert_after（got: " + action + "）",
      )
      continue
    }
    // 字段级寻址（功能②，规划 §4.1 / §4.5 D）：path / value 与互斥规则。
    // 结构性检查在这里；指针语法（/ 开头、~ 转义）在 resolve_field_ops 里
    // 由 parse_pointer 报。
    let has_path = obj.get("path") is Some(_)
    let raw_path = field_string_or(obj, "path", "")
    let has_value = obj.get("value") is Some(_)
    let value = obj.get("value")
    let has_message_key = obj.get("message") is Some(_)
    if has_path {
      if field_string(obj, "path") is None {
        errors.push(where_op + "path 必须是字符串（JSON Pointer）")
        continue
      }
      if raw_path.is_empty() {
        errors.push(where_op + "path 不能为空串；整条消息操作请省略 path")
        continue
      }
      if has_message_key {
        errors.push(where_op + "path 与 message 二选一")
        continue
      }
      if action != "delete" && !has_value {
        errors.push(where_op + "带 path 的 " + action + " 需要 value")
        continue
      }
      if action == "delete" && has_value {
        errors.push(where_op + "delete 不带 value")
        continue
      }
      ops.push({
        target_line,
        target_op,
        target_index,
        action,
        message: None,
        target_path: raw_path,
        field_action: action,
        value,
        by: field_string_or(obj, "by", fallback_by),
        reason: field_string_or(obj, "reason", fallback_reason),
      })
      continue
    }
    if has_value {
      errors.push(where_op + "不带 path 时不需要 value")
      continue
    }
    let message = match action {
      "replace" | "insert_after" =>
        // 严格解码（m-3/m-7/m-8）：未知 content type、空 content、tool_call 的
        // id / name / arguments 任一为空或非字符串、空 tool_call_id 都拒 ——
        // 宽松解码会静默丢块 / 置空字段写出坏消息。文案把全部原因列出来，真因
        // 一定在其中（不再让「id 为空」被「toolResult 悬空」这种下游症状掩盖）。
        match decode_message_strict(obj_field(obj, "message")) {
          Some(message) => Some(message)
          None => {
            errors.push(
              where_op +
              "message 缺失或无法严格解码（未知 content type / 空 content / tool_call 的 id、name、arguments 必须是非空字符串 / text、thinking 块的 text 与 image 块的 url 必须是非空字符串 / toolResult 的 tool_call_id 不能为空）",
            )
            continue
          }
        }
      _ => None
    }
    ops.push({
      target_line,
      target_op,
      target_index,
      action,
      message,
      target_path: "",
      field_action: action,
      value: None,
      by: field_string_or(obj, "by", fallback_by),
      reason: field_string_or(obj, "reason", fallback_reason),
    })
  }
  (ops, errors)
}

///|
/// 把一条 op 变成投影记录行（append-only，历史行不动）。字段级 op 的
/// 记录：action 恒为 replace（落盘动作），另带 field:{action, path, value?}
/// 审计字段（回放忽略它，旧二进制读新文件只见 replace + message，前向兼容）。
fn project_record_line(op : PatchOp) -> Json {
  let target_fields : Array[(String, Json)] = [("line", jint(op.target_line))]
  if !op.target_op.is_empty() {
    target_fields.push(("op", jstr(op.target_op)))
  }
  if op.target_index >= 0 {
    target_fields.push(("index", jint(op.target_index)))
  }
  let fields : Array[(String, Json)] = [
    ("op", jstr("project")),
    ("target", jobj(target_fields)),
    ("action", jstr(op.action)),
  ]
  let fields = match op.message {
    Some(message) => {
      let fields = fields.copy()
      fields.push(("message", encode_message(message)))
      fields
    }
    None => fields
  }
  let fields = if !op.target_path.is_empty() {
    let audit : Array[(String, Json)] = [
      ("action", jstr(op.field_action)),
      ("path", jstr(op.target_path)),
    ]
    match op.value {
      Some(value) => audit.push(("value", value))
      None => ()
    }
    let fields = fields.copy()
    fields.push(("field", jobj(audit)))
    fields
  } else {
    fields
  }
  let fields = fields.copy()
  fields.push(("ts", jint64(@sys.now())))
  fields.push(("by", jstr(op.by)))
  fields.push(("reason", jstr(op.reason)))
  jobj(fields)
}

///|
/// 字段级 op → 整条 replace（规划 §4.3，关键决策）：patch 时解析，所有
/// 寻址 / 类型 / 严格解码错误都在落盘前报出，文件不动。
///
/// 对每条带 path 的 op：base = 条目当前消息（同一 ops[] 里前序 op 改过则取
/// 前序结果 —— overlay 逐条叠加）→ pointer 三语义改树 → 整条严格解码 →
/// op 改写为 replace + message。at[i] 是 ops[i] 已定位的条目下标。
/// 多条 field op 打同一条目：每条记录的 message 是累计结果，回放按文件
/// 顺序逐条 replace，终态与模拟一致（现有等价比对覆盖）。
fn resolve_field_ops(
  file : TranscriptFile,
  ops : Array[PatchOp],
  at : Array[Int],
) -> Result[Array[PatchOp], Array[String]] {
  let errors : Array[String] = []
  // 条目下标 → 当前消息（前序 op 改过则取前序结果）。
  let overlay : Map[Int, @message.Message] = Map([])
  let resolved : Array[PatchOp] = []
  for index in 0..<ops.length() {
    let op = ops[index]
    if op.target_path.is_empty() {
      // 消息级 replace 改写了消息：后续 field op 以改写结果为 base。
      match op.message {
        Some(message) => overlay.set(at[index], message)
        None => ()
      }
      resolved.push(op)
      continue
    }
    let where_op = if ops.length() > 1 {
      "ops[" + index.to_string() + "]: "
    } else {
      ""
    }
    let line_desc = "line " + op.target_line.to_string()
    // /role 是消息判别字段（规划 §4.5 D）：改 role = 换消息种类，那是
    // 整条 replace 的事。
    if op.target_path == "/role" {
      errors.push(
        where_op + line_desc + ": role 是消息判别字段；要换整条消息请不带 path",
      )
      continue
    }
    let tokens = match parse_pointer(op.target_path) {
      Ok(tokens) => tokens
      Err(err) => {
        errors.push(where_op + line_desc + ": " + err.message)
        continue
      }
    }
    let base = match overlay.get(at[index]) {
      Some(message) => message
      None => file.entries[at[index]].message
    }
    let root = encode_message(base)
    let edited = match op.action {
      "replace" =>
        match op.value {
          Some(value) =>
            pointer_set(root, op.target_path, tokens, value, line_desc)
          None =>
            Err({
              kind: Malformed,
              path: op.target_path,
              message: "带 path 的 replace 需要 value",
            })
        }
      "delete" => pointer_remove(root, op.target_path, tokens, line_desc)
      "insert_after" =>
        match op.value {
          Some(value) =>
            pointer_insert_after(root, op.target_path, tokens, value, line_desc)
          None =>
            Err({
              kind: Malformed,
              path: op.target_path,
              message: "带 path 的 insert_after 需要 value",
            })
        }
      _ =>
        Err({
          kind: Malformed,
          path: op.target_path,
          message: "action 必须是 replace | delete | insert_after",
        })
    }
    let edited_root = match edited {
      Ok(root) => root
      Err(err) => {
        errors.push(where_op + err.message)
        continue
      }
    }
    let message = match decode_message_strict(edited_root) {
      Some(message) => message
      None => {
        errors.push(
          where_op +
          line_desc +
          ": 改写后的整条消息无法严格解码（未知 content type / 空 content / 块的必需字段不全）",
        )
        continue
      }
    }
    overlay.set(at[index], message)
    resolved.push({
      target_line: op.target_line,
      target_op: op.target_op,
      target_index: op.target_index,
      action: "replace",
      message: Some(message),
      target_path: op.target_path,
      field_action: op.field_action,
      value: op.value,
      by: op.by,
      reason: op.reason,
    })
  }
  if !errors.is_empty() {
    return Err(errors)
  }
  Ok(resolved)
}

///|
/// 对事实来源文件应用一次 patch：append-only 追加投影记录。
///
/// 流程：回放 → 逐条按 ref 定位 → 内存里模拟「归一化前缀 + 全部投影行」
/// 追加后的整份回放 → 校验做差（只对 patch 引入的增量负责）→ 全过才真正
/// 追加 → 落盘后重读再校验。任何校验失败文件都不动；落盘后失败则
/// `written=true` 明确告知（不要盲目重试）。
pub async fn apply_patch(path : String, patch : Json) -> PatchOutcome {
  let file = match read_transcript(path) {
    Some(file) => file
    None => return patch_outcome_failed(["会话文件不存在或不可读: " + path])
  }
  let (ops, parse_errors) = parse_patch_ops(patch)
  if !parse_errors.is_empty() {
    return patch_outcome_failed(parse_errors)
  }
  if ops.is_empty() {
    return patch_outcome_failed(["patch 里没有可执行的操作"])
  }
  // 逐条定位（都相对文件当前内容），但**按 ops 顺序模拟删除效果**：
  // 前面的 op 把目标删了，后面的 op 再 replace/delete 同一条目是顺序错误，
  // 必须明确报错而不是让回放静默跳过（回放对已删条目的 replace 是 no-op）。
  // `[delete X, insert_after X]` 仍是合法用法（插入是合成条目，不受删除影响）。
  // 字段级 op 的落盘动作是 replace，沿用既有顺序预检（规划 §4.5 E）：
  // [整条 delete L, field-* L] 拒、[field-* L, 整条 delete L] 放行。
  let deleted_by_ops : Array[Bool] = []
  for _ in 0..<file.entries.length() {
    deleted_by_ops.push(false)
  }
  let at : Array[Int] = []
  for op in ops {
    let matches : Array[Int] = []
    for index in 0..<file.entries.length() {
      let entry = file.entries[index]
      if entry.ref.line != op.target_line {
        continue
      }
      if !op.target_op.is_empty() && entry.ref.op != op.target_op {
        continue
      }
      if op.target_index >= 0 && entry.ref.index != op.target_index {
        continue
      }
      matches.push(index)
    }
    if matches.is_empty() {
      return patch_outcome_failed([
        "target.line=" +
        op.target_line.to_string() +
        " 在 transcript 里不存在（先 session get 看最新的 ref）",
      ])
    }
    if op.target_index < 0 && matches.length() > 1 {
      return patch_outcome_failed([
        "target.line=" +
        op.target_line.to_string() +
        " 是 compact 批（" +
        matches.length().to_string() +
        " 条），必须给 target.index 消歧",
      ])
    }
    let index = matches[0]
    at.push(index)
    let target = file.entries[index]
    // replace 对已删目标（文件或前面的 op 删的）是顺序错误，明确报错；
    // delete 幂等（回放会再记一次 projected_by），重复删放行。
    // 字段级 op 不管原词是什么，落盘都是整条 replace，同 replace 口径。
    let acts_as_replace = op.action == "replace" || !op.target_path.is_empty()
    if acts_as_replace && (target.deleted || deleted_by_ops[index]) {
      return patch_outcome_failed([
        "target.line=" +
        op.target_line.to_string() +
        " 已被投影删除（文件或前面的 op），不能再对它执行 replace",
      ])
    }
    if op.action == "delete" && op.target_path.is_empty() {
      deleted_by_ops[index] = true
    }
  }
  // 字段级 op → 整条 replace（规划 §4.3）：寻址 / 类型 / 严格解码错误
  // 全部在这里报出，文件不动。
  let ops = match resolve_field_ops(file, ops, at) {
    Ok(ops) => ops
    Err(errors) => return patch_outcome_failed(errors)
  }
  // 拼投影记录行（ops 顺序 = 文件顺序）。
  let records : Array[String] = []
  for op in ops {
    records.push(project_record_line(op).stringify())
  }
  // 内存里模拟：与 append_file 完全相同的归一化前缀，两边字节一致。
  // existing 直接用 read_transcript 已读的原文（m-4：二次读取有 TOCTOU 窗口）。
  let existing = file.text
  let prefix = append_prefix(existing)
  let simulated = existing + prefix + records.join("\n") + "\n"
  let acc = replay_file(simulated, file.session_id)
  let entries_after = apply_projects(acc)
  // 基线做差：只对 patch 引入的增量负责。
  let errors_before = validate_entries(file.entries)
  let errors_after = validate_entries(entries_after)
  let new_errors = new_errors_only(errors_after, errors_before)
  if !new_errors.is_empty() {
    return patch_outcome_failed(new_errors)
  }
  // 校验通过，真正追加（append-only：历史行不动）。
  append_file(path, records) catch {
    err => return patch_outcome_failed([err.to_string()])
  }
  let first_line = count_lines(existing) + 1
  // 落盘后重读再校验：盘上的内容必须与模拟一致。失败时 written=true，
  // 调用方不能假设文件没动。
  let reread = match read_transcript(path) {
    Some(reread) => reread
    None =>
      return patch_outcome_failed(
        ["追加后重读失败: " + path],
        written=true,
        line=Some(first_line),
      )
  }
  let reread_errors = new_errors_only(
    validate_entries(reread.entries),
    errors_before,
  )
  if !reread_errors.is_empty() {
    return patch_outcome_failed(
      reread_errors,
      written=true,
      line=Some(first_line),
    )
  }
  // 等价比对：做差只能发现「新增错误」，发现不了「投影静默丢失」（盘上投影行
  // 被并发写坏时回放跳过 → 与 patch 前一致 → 做差为 0）。所以逐条比对盘上
  // 内容与模拟结果，不一致就按失败处理（written=true，不要重试）。
  let mismatch = if reread.entries.length() != entries_after.length() {
    true
  } else {
    let mut diff = false
    for index in 0..<entries_after.length() {
      let want = entries_after[index]
      let got = reread.entries[index]
      if want.ref.line != got.ref.line ||
        want.ref.op != got.ref.op ||
        want.ref.index != got.ref.index ||
        want.deleted != got.deleted ||
        encode_message(want.message) != encode_message(got.message) {
        diff = true
        break
      }
    }
    diff
  }
  if mismatch {
    return patch_outcome_failed(
      ["盘上内容与模拟结果不一致（可能被并发写入）：不要重试，先 session get 看现状"],
      written=true,
      line=Some(first_line),
    )
  }
  {
    ok: true,
    written: true,
    errors: [],
    line: Some(first_line),
    entry_count: Some(reread.entries.length()),
    message_count: Some(entries_messages(reread.entries).length()),
  }
}

///|
/// patch 结果 → JSON（stdout 反馈给调用方）。
pub fn patch_outcome_json(outcome : PatchOutcome) -> Json {
  let num = fn(value : Int?) -> Json {
    match value {
      Some(value) => jint(value)
      None => Json::null()
    }
  }
  let errors : Array[Json] = []
  for error in outcome.errors {
    errors.push(jstr(error))
  }
  jobj([
    ("ok", jbool(outcome.ok)),
    ("written", jbool(outcome.written)),
    ("line", num(outcome.line)),
    ("entries", num(outcome.entry_count)),
    ("messages", num(outcome.message_count)),
    ("errors", jarr(errors)),
  ])
}

///|
/// target.line / index 的严格整数解析（m-8）：必须是 ≥0 的整数，浮点
/// （5.9）与负数都拒绝 —— 宽松版会把 5.9 截断成第 5 行。
fn field_line_int(obj : Map[String, Json], key : String) -> Int {
  match obj.get(key) {
    Some(Number(n)) =>
      if n >= 0.0 && n == n.floor() {
        n.to_int()
      } else {
        -1
      }
    _ => -1
  }
}
