// transcript：会话事实来源文件（traces/ 下的 JSONL）→ 中间态 JSON。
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
//    校验不过就一个字节都不写。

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
  let acc = replay_file(text, id)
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
  /// 文件总行数（追加投影时会用到）。
  line_count : Int
}

///|
/// transcript → 中间态 JSON。每条带 `ref`（指回 JSONL 行），投影痕迹
/// （`projected_by` / `deleted`）一并给出 —— 覆盖发生在哪一目了然。
pub fn transcript_json(file : TranscriptFile) -> Json {
  let items : Array[Json] = []
  for entry in file.entries {
    let projected : Array[Json] = []
    for line in entry.projected_by {
      projected.push(jint(line))
    }
    items.push(
      jobj([
        ("ref", jobj([
          ("line", jint(entry.ref.line)),
          ("op", jstr(entry.ref.op)),
          ("index", jint(entry.ref.index)),
        ])),
        ("projected_by", jarr(projected)),
        ("deleted", jbool(entry.deleted)),
        ("message", encode_message(entry.message)),
      ]),
    )
  }
  let model = match file.model {
    Some(model) =>
      jobj([
        ("provider", jstr(model.provider)),
        ("model", jstr(model.model_id)),
        ("thinking", jstr(model.thinking_level)),
      ])
    None => Json::null()
  }
  jobj([
    ("session", jstr(file.session_id)),
    ("trace", jstr(file.path)),
    ("model", model),
    ("entries", jarr(items)),
  ])
}

// ─── 完整性校验 ────────────────────────────────────────────────────────────────

///|
/// 校验 transcript 能不能安全交给 LLM。
///
/// 规则（严格口径，patch 的落盘门槛）：
///
/// 1. 至少剩一条未删除的消息；
/// 2. 每条消息都能「编码 → 解码」无损往返（JSON 结构完整）；
/// 3. `toolResult` 的 `tool_call_id` 必须能在它**之前**的 assistant 消息里找到；
/// 4. assistant 的每个 tool call 必须在**之后**有同 id 的 `toolResult` 接住。
///
/// 返回错误清单；空数组 = 通过。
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

// ─── patch ───────────────────────────────────────────────────────────────────────

///|
/// patch 的结果。
pub(all) struct PatchOutcome {
  /// 是否已落盘。false 时 `errors` 说明原因（文件没动）。
  ok : Bool
  errors : Array[String]
  /// 成功时：新投影记录所在的行号、投影后的条目数 / 消息数。
  line : Int?
  entry_count : Int?
  message_count : Int?
}

///|
fn patch_outcome_failed(errors : Array[String]) -> PatchOutcome {
  { ok: false, errors, line: None, entry_count: None, message_count: None }
}

///|
/// 解析 patch 请求。接受形状：
///
/// ```json
/// {"target":{"line":12},
///  "action":"replace" | "delete" | "insert_after",
///  "message":{...},            // replace / insert_after 必填
///  "by":"agent", "reason":"…"}
/// ```
fn parse_patch(json : Json) -> (Int, String, @message.Message?, String, String, Array[String]) {
  let errors : Array[String] = []
  let obj = match json {
    Object(obj) => obj
    _ => {
      errors.push("patch 必须是 JSON 对象")
      return (-1, "", None, "", "", errors)
    }
  }
  let target_line = match field_object(obj, "target") {
    Some(target) => field_int(target, "line").unwrap_or(-1)
    None => -1
  }
  if target_line <= 0 {
    errors.push("target.line 缺失或非法（必须是事实来源文件里的 1-based 行号）")
  }
  let action = field_string_or(obj, "action", "")
  if action != "replace" && action != "delete" && action != "insert_after" {
    errors.push("action 必须是 replace | delete | insert_after")
  }
  let message = match action {
    "replace" | "insert_after" =>
      match decode_message(obj_field(obj, "message")) {
        Some(message) => Some(message)
        None => {
          errors.push("message 缺失或无法解码成一条对话消息")
          None
        }
      }
    _ => None
  }
  let by = field_string_or(obj, "by", "agent")
  let reason = field_string_or(obj, "reason", "")
  (target_line, action, message, by, reason, errors)
}

///|
/// 对事实来源文件应用一次 patch：append-only 追加一条投影记录。
///
/// 流程：回放 → 定位 ref → 内存里模拟追加 → `validate_entries` 严格校验 →
/// 全部通过才真正追加 → 落盘后重读再校验一遍。任何一步失败文件都不动。
pub async fn apply_patch(path : String, patch : Json) -> PatchOutcome {
  let file = match read_transcript(path) {
    Some(file) => file
    None => return patch_outcome_failed(["会话文件不存在或不可读: " + path])
  }
  let (target_line, action, message, by, reason, errors) = parse_patch(patch)
  if !errors.is_empty() {
    return patch_outcome_failed(errors)
  }
  // 定位目标条目（按 ref.line；同一行的 compact 批里取第一条）。
  let mut at = -1
  for index in 0..<file.entries.length() {
    if file.entries[index].ref.line == target_line {
      at = index
      break
    }
  }
  if at < 0 {
    return patch_outcome_failed([
      "target.line=" +
      target_line.to_string() +
      " 在 transcript 里不存在（先 session get 看最新的 ref）",
    ])
  }
  let target = file.entries[at]
  if action != "insert_after" && target.deleted {
    return patch_outcome_failed([
      "target.line=" + target_line.to_string() + " 已被投影删除，不能再覆盖",
    ])
  }
  // 拼投影记录行。
  let fields : Array[(String, Json)] = [
    ("op", jstr("project")),
    ("target", jobj([("line", jint(target_line))])),
    ("action", jstr(action)),
    ("ts", jint64(@sys.now())),
    ("by", jstr(by)),
    ("reason", jstr(reason)),
  ]
  match message {
    Some(message) => fields.push(("message", encode_message(message)))
    None => ()
  }
  let record = jobj(fields).stringify()
  // 内存里模拟：追加后的整份回放 + 严格校验。
  let existing = @sys.read_text_lossy(path) catch {
    _ => return patch_outcome_failed(["会话文件读取失败: " + path])
  }
  let simulated = existing + record + "\n"
  let acc = replay_file(simulated, file.session_id)
  let entries = apply_projects(acc)
  let validation = validate_entries(entries)
  if !validation.is_empty() {
    return patch_outcome_failed(validation)
  }
  // 校验通过，真正追加（append-only：历史行不动）。
  append_file(path, [record]) catch {
    err => return patch_outcome_failed([err.to_string()])
  }
  // 落盘后重读再校验：盘上的内容必须和模拟一致。
  let reread = match read_transcript(path) {
    Some(reread) => reread
    None => return patch_outcome_failed(["追加后重读失败: " + path])
  }
  let reread_errors = validate_entries(reread.entries)
  if !reread_errors.is_empty() {
    return patch_outcome_failed(reread_errors)
  }
  {
    ok: true,
    errors: [],
    line: Some(file.line_count + 1),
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
    ("line", num(outcome.line)),
    ("entries", num(outcome.entry_count)),
    ("messages", num(outcome.message_count)),
    ("errors", jarr(errors)),
  ])
}
