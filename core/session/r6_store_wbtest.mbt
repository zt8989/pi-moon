// R6-M3 回归：容忍槽位对齐的豁免收紧（3224e74 回归修复）。
//
// 3224e74 对文件侧被 replace 过 / 合成的槽位无条件豁免，kept 的任意一条都
// 能「对上」它们 —— resume 带旧 replace + 本回合新 insert_after 会静默丢
// U1（P5）或错位（P4/P6/P8），新 delete 末条会静默复活（P7）。收紧后：
// 只有 replace 槽位可豁免且比对投影前原文；合成条目只在内存与视图相等
// （resume 已带的老插入）时放行；内存藏着被删消息一律转兜底告警。

///|
fn r6_user_msg(text : String, ts : Int64) -> @message.Message {
  @message.UserMsg({
    content: [@message.Text(text)],
    timestamp: ts,
    compaction_summary: false,
    tokens_before: 0,
  })
}

///|
fn r6_asst_msg(text : String, ts : Int64) -> @message.Message {
  @message.AssistantMsg({
    content: [@message.Text(text)],
    stop_reason: "stop",
    error_message: None,
    usage: None,
    timestamp: ts,
  })
}

///|
fn r6_compact_summary() -> @message.Message {
  @message.UserMsg({
    content: [@message.Text("<summary>摘要</summary>")],
    timestamp: 100,
    compaction_summary: true,
    tokens_before: 10,
  })
}

///|
fn r6_texts_of(messages : Array[@message.Message]) -> String {
  let out : Array[String] = []
  for m in messages {
    out.push(@message.contents_text(m.content()))
  }
  out.join(",")
}

///|
fn r6_kept_from(messages : Array[@message.Message], from : Int) -> Array[@message.Message] {
  let out : Array[@message.Message] = []
  for i in from..<messages.length() {
    out.push(messages[i])
  }
  out
}

///|
fn r6_summary_plus(kept : Array[@message.Message]) -> Array[@message.Message] {
  let out : Array[@message.Message] = [r6_compact_summary()]
  for m in kept {
    out.push(m)
  }
  out
}

///|
fn r6_patch(target_line : Int, action : String, msg_json : String) -> @json.Json {
  @json.parse(
    "{\"target\":{\"line\":" +
    target_line.to_string() +
    ",\"op\":\"message\"},\"action\":\"" +
    action +
    "\",\"message\":" +
    msg_json +
    "}",
  ) catch {
    _ => abort("r6_patch: bad json")
  }
}

///|
fn r6_user_json(text : String, ts : Int64) -> String {
  "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" +
  text +
  "\"}],\"timestamp\":" +
  ts.to_string() +
  ",\"compaction_summary\":false,\"tokens_before\":0}"
}

///|
fn r6_asst_json(text : String, ts : Int64) -> String {
  "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"" +
  text +
  "\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":" +
  ts.to_string() +
  "}"
}

///|
/// 造两回合文件 [U1=你好, A1=你好呀, U2=第二问, A2=第二答]，
/// 返回回合 2 后的 state（messages 已是四条）。
async fn r6_two_turn_file(path : String, id : String) -> @state.AgentState {
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, id)
  let (writer, _) = writer.flush(state) catch { err => abort(err.to_string()) }
  let messages = [
    state.messages[0],
    state.messages[1],
    r6_user_msg("第二问", 20),
    r6_asst_msg("第二答", 21),
  ]
  let turn2 = { ..state, messages }
  let (_, _) = writer.flush(turn2) catch { err => abort(err.to_string()) }
  turn2
}

///|
async fn r6_line_at(path : String, index : Int) -> Int {
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  file.entries[index].ref.line
}

///|
/// 形状工厂：resume 带旧 replace A1→A1'，再打本回合新 patch（文件侧）。
/// 返回（resume 内存, 合并结果）。
async fn r6_resume_replace_then(
  path : String,
  patches : Array[(String, Int, String, String)],
) -> (Array[@message.Message], ProjectionMergeOutcome) {
  let _ = r6_two_turn_file(path, "s-r6m3")
  let a1 = r6_line_at(path, 1)
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("投影后的回答", 5))).ok,
  )
  let resumed = match load_session(path, "s-r6m3") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  for patch in patches {
    let (action, index, _text, msg_json) = patch
    let line = r6_line_at(path, index)
    let json = if action == "delete" { "null" } else { msg_json }
    assert_true(apply_patch(path, r6_patch(line, action, json)).ok)
  }
  let compacted = r6_summary_plus(resumed.messages)
  let outcome = projection_merge(path, compacted)
  (resumed.messages, outcome)
}

///|
/// P1：新 replace A2 —— 新投影进 compact，全部合并。
async test "R6-M3 P1：resume 旧 replace + 新 replace A2 → 合并" {
  let path = session_test_path("r6-m3-p1")
  let (memory, outcome) = r6_resume_replace_then(
    path,
    [("replace", 3, "新投影的第二答", r6_user_json("新投影的第二答", 30))],
  )
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  assert_eq(
    r6_texts_of(outcome.messages),
    "<summary>摘要</summary>,你好,投影后的回答,第二问,新投影的第二答",
  )
  let _ = memory
  remove_file(path)
}

///|
/// P2：新 replace U2 + A2 —— 两个 replace 槽位都合并。
async test "R6-M3 P2：resume 旧 replace + 新 replace×2 → 合并" {
  let path = session_test_path("r6-m3-p2")
  let (memory, outcome) = r6_resume_replace_then(
    path,
    [
      ("replace", 3, "新投影的第二答", r6_user_json("新投影的第二答", 30)),
      ("replace", 2, "新投影的第二问", r6_user_json("新投影的第二问", 29)),
    ],
  )
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  assert_eq(
    r6_texts_of(outcome.messages),
    "<summary>摘要</summary>,你好,投影后的回答,新投影的第二问,新投影的第二答",
  )
  let _ = memory
  remove_file(path)
}

///|
/// P5：新 insert_after A1→X —— 修前静默丢 U1「你好」（false/false）；修后
/// 位移类投影不豁免，转兜底告警，内存原样（四条全在）。
async test "R6-M3 P5：新 insert_after 中插 → 兜底告警，内存不丢" {
  let path = session_test_path("r6-m3-p5")
  let (memory, outcome) = r6_resume_replace_then(
    path,
    [("insert_after", 1, "中插X", r6_user_json("中插X", 22))],
  )
  assert_false(outcome.dropped)
  assert_true(outcome.unmerged)
  // 合并被拒：输出就是内存原样，U1「你好」一条不少。
  assert_eq(r6_texts_of(outcome.messages), r6_texts_of(r6_summary_plus(memory)))
  assert_true(r6_texts_of(outcome.messages).contains("你好"))
  remove_file(path)
}

///|
/// P4：新 insert_after A2→X（尾部）—— 修前错位 + 误导性 dropped；修后兜底。
async test "R6-M3 P4：新 insert_after 尾插 → 兜底告警" {
  let path = session_test_path("r6-m3-p4")
  let (memory, outcome) = r6_resume_replace_then(
    path,
    [("insert_after", 3, "尾插X", r6_user_json("尾插X", 23))],
  )
  assert_false(outcome.dropped)
  assert_true(outcome.unmerged)
  assert_eq(r6_texts_of(outcome.messages), r6_texts_of(r6_summary_plus(memory)))
  remove_file(path)
}

///|
/// P6：新 replace A2 + insert_after A2→X —— 修前丢两条 + 错位；修后兜底。
async test "R6-M3 P6：新 replace + 尾插 → 兜底告警" {
  let path = session_test_path("r6-m3-p6")
  let (memory, outcome) = r6_resume_replace_then(
    path,
    [
      ("replace", 3, "新投影的第二答", r6_user_json("新投影的第二答", 30)),
      ("insert_after", 3, "尾插X", r6_user_json("尾插X", 23)),
    ],
  )
  assert_false(outcome.dropped)
  assert_true(outcome.unmerged)
  assert_eq(r6_texts_of(outcome.messages), r6_texts_of(r6_summary_plus(memory)))
  remove_file(path)
}

///|
/// P7：新 replace A2 + delete A2 —— 修前走分支 2 静默复活；修后兜底告警，
/// 内存如实保留（复活有告警，不再无声）。
async test "R6-M3 P7：新 replace+delete 末条 → 兜底告警，不静默复活" {
  let path = session_test_path("r6-m3-p7")
  let (memory, outcome) = r6_resume_replace_then(
    path,
    [
      ("replace", 3, "新投影的第二答", r6_user_json("新投影的第二答", 30)),
      ("delete", 3, "", "null"),
    ],
  )
  assert_false(outcome.dropped)
  assert_true(outcome.unmerged)
  assert_eq(r6_texts_of(outcome.messages), r6_texts_of(r6_summary_plus(memory)))
  remove_file(path)
}

///|
/// P3：新 delete U2（中部）—— 一直走兜底告警，维持不回退。
async test "R6-M3 P3：新 delete U2 → 兜底告警" {
  let path = session_test_path("r6-m3-p3")
  let (memory, outcome) = r6_resume_replace_then(path, [("delete", 2, "", "null")])
  assert_false(outcome.dropped)
  assert_true(outcome.unmerged)
  assert_eq(r6_texts_of(outcome.messages), r6_texts_of(r6_summary_plus(memory)))
  remove_file(path)
}

///|
/// P9（P5 形状落盘回放）：unmerged 时不产生吞消息的 compact —— flush 原样
/// 内存，回放一条不少。
async test "R6-M3 P9：P5 拒合并后落盘回放，四条全在" {
  let path = session_test_path("r6-m3-p9")
  let turn2 = r6_two_turn_file(path, "s-r6m3p9")
  let a1 = r6_line_at(path, 1)
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("投影后的回答", 5))).ok,
  )
  let resumed = match load_session(path, "s-r6m3p9") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  assert_true(
    apply_patch(path, r6_patch(a1, "insert_after", r6_user_json("中插X", 22))).ok,
  )
  let outcome = projection_merge(path, r6_summary_plus(resumed.messages))
  assert_true(outcome.unmerged)
  let writer = SessionWriter::restored(path, resumed)
  let compacted = {
    ..turn2,
    session_path: path,
    compaction_epoch: 1,
    messages: outcome.messages,
  }
  let (_, _) = writer.flush(compacted) catch { err => abort(err.to_string()) }
  let reloaded = match load_session(path, "s-r6m3p9") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  // 回放 = 内存原样（summary + 4 条），U1「你好」没有被吞。
  assert_eq(r6_texts_of(reloaded.messages), "<summary>摘要</summary>,你好,投影后的回答,第二问,第二答")
  remove_file(path)
}

///|
/// 老 delete（resume 已回放、原消息不在内存）+ 新 replace —— 必须仍然合并。
async test "R6-M3 老 delete + 新 replace A2 → 照常合并" {
  let path = session_test_path("r6-m3-oldel")
  let _ = r6_two_turn_file(path, "s-r6m3old")
  let u2 = r6_line_at(path, 2)
  assert_true(apply_patch(path, r6_patch(u2, "delete", "null")).ok)
  let resumed = match load_session(path, "s-r6m3old") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  // resume 后内存：U1, A1, 第二答（U2 已删）。
  assert_eq(r6_texts_of(resumed.messages), "你好,你好呀,第二答")
  let a2 = r6_line_at(path, 3)
  assert_true(
    apply_patch(path, r6_patch(a2, "replace", r6_user_json("新投影的第二答", 30))).ok,
  )
  let outcome = projection_merge(path, r6_summary_plus(resumed.messages))
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  assert_eq(
    r6_texts_of(outcome.messages),
    "<summary>摘要</summary>,你好,你好呀,新投影的第二答",
  )
  remove_file(path)
}

///|
/// 老 insert（resume 已带合成条目，内存与视图相等）+ 新 replace —— 必须合并，
/// 老插入不把整体拖进兜底。
async test "R6-M3 老 insert + 新 replace A2 → 照常合并" {
  let path = session_test_path("r6-m3-ins")
  let _ = r6_two_turn_file(path, "s-r6m3ins")
  let a1 = r6_line_at(path, 1)
  assert_true(
    apply_patch(path, r6_patch(a1, "insert_after", r6_user_json("老插入X", 6))).ok,
  )
  let resumed = match load_session(path, "s-r6m3ins") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  assert_eq(r6_texts_of(resumed.messages), "你好,你好呀,老插入X,第二问,第二答")
  let a2 = r6_line_at(path, 4)
  assert_true(
    apply_patch(path, r6_patch(a2, "replace", r6_user_json("新投影的第二答", 30))).ok,
  )
  let outcome = projection_merge(path, r6_summary_plus(resumed.messages))
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  assert_eq(
    r6_texts_of(outcome.messages),
    "<summary>摘要</summary>,你好,你好呀,老插入X,第二问,新投影的第二答",
  )
  remove_file(path)
}

///|
/// 基线回归（R5 B-1″ / acc3 形状）：无投影差异的普通压缩，kept 前缀 ↔ 文件
/// 后缀对齐不受收紧影响。
async test "R6-M3 基线：无投影时 kept 前缀对齐照常合并" {
  let path = session_test_path("r6-m3-base")
  let turn2 = r6_two_turn_file(path, "s-r6m3base")
  // 内存比文件多出未 flush 的两条（本回合新消息），无任何投影。
  let kept = r6_kept_from(turn2.messages, 2)
  let outcome = projection_merge(path, r6_summary_plus(kept))
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  assert_eq(r6_texts_of(outcome.messages), "<summary>摘要</summary>,第二问,第二答")
  remove_file(path)
}
