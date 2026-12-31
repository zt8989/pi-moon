// transcript / session get / session patch —— 离线测试，会真写临时文件（native）。
//
// 铁律的验证：
// 1. patch 是 append-only：历史行一个字不动，文件只是变长；
// 2. patch 先模拟后落盘：校验不过文件不变；
// 3. 投影在回放时覆盖原记录，ref 能定位原始行。

///|
async test "session patch：replace 追加投影，历史行不动，get 出投影痕迹" {
  let path = session_test_path("patch-replace")
  remove_file(path)
  // 先落一份一问一答的会话。
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let before = (@fs.read_file(path) catch { _ => abort("missing") }).binary()
  let before_text = @utf8.decode_lossy(before)
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_true(file.entries.length() >= 2)
  // 覆盖第一条 user 消息。
  let user_line = file.entries[0].ref.line
  let patch = @json.parse(
    "{\"target\":{\"line\":" +
    user_line.to_string() +
    "},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"改过的问题\"}],\"timestamp\":3,\"compaction_summary\":false,\"tokens_before\":0},\"by\":\"agent\",\"reason\":\"测试\"}",
  ) catch {
    _ => abort("patch json broken")
  }
  let outcome = apply_patch(path, patch)
  assert_true(outcome.ok)
  // append-only：投影行号 = 原行数 + 1，且历史行逐字不变。
  let after = (@fs.read_file(path) catch { _ => abort("missing") }).binary()
  let after_text = @utf8.decode_lossy(after)
  assert_true(after_text.has_prefix(before_text))
  assert_eq(outcome.line.unwrap_or(-1), before_text.split("\n").count())
  // 回放：投影覆盖了原消息。
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  match file2.entries[0].message {
    @message.UserMsg(part) => assert_eq(@message.contents_text(part.content), "改过的问题")
    _ => abort("not user")
  }
  assert_eq(file2.entries[0].projected_by.length(), 1)
  assert_eq(file2.entries[0].ref.line, user_line)
  // 校验通过（projection 后的消息序列合法）。
  assert_eq(validate_entries(file2.entries).length(), 0)
  remove_file(path)
}

///|
async test "session patch：校验不过文件不动（toolResult 悬空 / 全删）" {
  let path = session_test_path("patch-invalid")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (_, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let before = @utf8.decode_lossy((@fs.read_file(path) catch { _ => abort("missing") }).binary())
  // 不存在的行号。
  let bad_line = @json.parse("{\"target\":{\"line\":9999},\"action\":\"delete\"}")
  let outcome1 = apply_patch(path, bad_line catch { _ => abort("json") })
  assert_false(outcome1.ok)
  // 非法 action。
  let bad_action = @json.parse("{\"target\":{\"line\":4},\"action\":\"truncate\"}")
  let outcome2 = apply_patch(path, bad_action catch { _ => abort("json") })
  assert_false(outcome2.ok)
  // 文件一个字没变。
  let after = @utf8.decode_lossy((@fs.read_file(path) catch { _ => abort("missing") }).binary())
  assert_eq(after, before)
  remove_file(path)
}

///|
async test "投影 delete + insert_after：回放顺序正确" {
  let path = session_test_path("patch-insert")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (_, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let first_line = file.entries[0].ref.line
  // 在第一条后面插一条，再把第一条删掉。
  let insert = @json.parse(
    "{\"target\":{\"line\":" +
    first_line.to_string() +
    "},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"插入的\"}],\"timestamp\":99,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  let outcome1 = apply_patch(path, insert)
  assert_true(outcome1.ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let inserted_line = file2.entries[1].ref.line
  let del = @json.parse(
    "{\"target\":{\"line\":" +
    first_line.to_string() +
    "},\"action\":\"delete\"}",
  ) catch {
    _ => abort("json")
  }
  let outcome2 = apply_patch(path, del)
  assert_true(outcome2.ok)
  let file3 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_true(file3.entries[0].deleted)
  assert_false(file3.entries[1].deleted)
  assert_eq(file3.entries[1].ref.line, inserted_line)
  let messages = entries_messages(file3.entries)
  match messages[0] {
    @message.UserMsg(part) => assert_eq(@message.contents_text(part.content), "插入的")
    _ => abort("not user")
  }
  assert_eq(validate_entries(file3.entries).length(), 0)
  remove_file(path)
}

///|
async test "toolResult 悬空：patch 后校验必须失败" {
  let path = session_test_path("patch-dangling")
  remove_file(path)
  // 手拼：user → assistant(带 tool call) → toolResult。
  let call_json = "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}],\"stop_reason\":\"toolUse\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}\n{\"op\":\"message\",\"message\":{\"role\":\"toolResult\",\"tool_call_id\":\"c1\",\"tool_name\":\"bash\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"is_error\":false,\"timestamp\":3}}\n{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}"
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" + call_json
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  // 删掉 toolResult → assistant 的 tool call 悬空 → 校验失败，文件不动。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let tool_result_line = file.entries[1].ref.line
  let del = @json.parse(
    "{\"target\":{\"line\":" +
    tool_result_line.to_string() +
    "},\"action\":\"delete\"}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, del)
  assert_false(outcome.ok)
  assert_true(outcome.errors.length() > 0)
  // 直接校验也认得出悬空：把 toolResult 从回放里抦掉（内存模拟）后再验。
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let dangling : Array[TranscriptEntry] = []
  for entry in file2.entries {
    if entry.ref.line != tool_result_line {
      dangling.push(entry)
    }
  }
  assert_true(validate_entries(dangling).length() > 0)
  remove_file(path)
}

// ─── 评审修复（M1–M6）对应测试 ──────────────────────────────────────────────────

///|
/// compact 一行携整份历史：ref 必须带 index 消歧，patch 才能命中正确条目。
async test "M1：compact 批内不带 index 被拒，带 index 命中对应条目" {
  let path = session_test_path("patch-compact-index")
  remove_file(path)
  // 手拼：header + compact（两条历史）。
  let compact = "{\"op\":\"compact\",\"messages\":[" +
    "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"压缩前第一条\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}," +
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"压缩前第二条\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}" +
    "]}"
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" + compact
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(file.entries.length(), 2)
  // 两条共享同一行（compact 行）。
  assert_eq(file.entries[0].ref.line, file.entries[1].ref.line)
  assert_eq(file.entries[1].ref.index, 1)
  let line = file.entries[1].ref.line
  // 不带 index：明确报错，不猜第一条。
  let no_index = @json.parse(
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"错\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, no_index)
  assert_false(outcome.ok)
  assert_true(outcome.errors[0].contains("index"))
  // 带 index:1：命中的是第二条（assistant）。
  let with_index = @json.parse(
    "{\"target\":{\"line\":" +
    line.to_string() +
    ",\"index\":1},\"action\":\"replace\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"改过的第二条\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}",
  ) catch {
    _ => abort("json")
  }
  let ok_outcome = apply_patch(path, with_index)
  assert_true(ok_outcome.ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(
    @message.contents_text(file2.entries[1].message.content()),
    "改过的第二条",
  )
  // 第一条没被误伤。
  assert_eq(
    @message.contents_text(file2.entries[0].message.content()),
    "压缩前第一条",
  )
  assert_eq(validate_entries(file2.entries).length(), 0)
  remove_file(path)
}

///|
async test "M2：ops 数组原子删除一对 call/result；单删其一仍被拒" {
  let path = session_test_path("patch-ops")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}],\"stop_reason\":\"toolUse\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"toolResult\",\"tool_call_id\":\"c1\",\"tool_name\":\"bash\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"is_error\":false,\"timestamp\":3}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"后续的话\"}],\"timestamp\":4,\"compaction_summary\":false,\"tokens_before\":0}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let assistant_line = file.entries[0].ref.line
  let result_line = file.entries[1].ref.line
  // 单删 toolResult：悬空 call 是本 patch 引入的增量 → 拒。
  let single = @json.parse(
    "{\"target\":{\"line\":" +
    result_line.to_string() +
    "},\"action\":\"delete\"}",
  ) catch {
    _ => abort("json")
  }
  assert_false(apply_patch(path, single).ok)
  // ops 数组：两条 delete 一次模拟、一次追加 → call 和 result 一起消失。
  let multi = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":" +
    result_line.to_string() +
    "},\"action\":\"delete\"}," +
    "{\"target\":{\"line\":" +
    assistant_line.to_string() +
    "},\"action\":\"delete\"}" +
    "],\"by\":\"agent\",\"reason\":\"删掉失败的调用\"}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, multi)
  assert_true(outcome.ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  // call 与 result 一起消失，第三条 user 还在。
  assert_true(file2.entries[0].deleted)
  assert_true(file2.entries[1].deleted)
  assert_false(file2.entries[2].deleted)
  assert_eq(validate_entries(file2.entries).length(), 0)
  remove_file(path)
}

///|
async test "M3：截断尾行（末尾无换行）时模拟与落盘一致，投影真正生效" {
  let path = session_test_path("patch-truncated")
  remove_file(path)
  // 末尾是崩溃留下的半行（无换行结尾）。
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"完好的消息\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"use"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let patch = @json.parse(
    "{\"target\":{\"line\":2},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"投影后的消息\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, patch)
  assert_true(outcome.ok)
  // 追加的投影行落在第 4 行（第 3 行是崩溃留下的坏半行，被补换行隔开、回放时跳过）。
  assert_eq(outcome.line.unwrap_or(-1), 4)
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(
    @message.contents_text(file.entries[0].message.content()),
    "投影后的消息",
  )
  assert_eq(validate_entries(file.entries).length(), 0)
  remove_file(path)
}

///|
async test "M5：存量悬空 call 不拦无关 patch；恶化存量才拒" {
  let path = session_test_path("patch-baseline")
  remove_file(path)
  // 存量：assistant 带 call c1 但没有 result（崩溃 / 中途 flush 的残留）。
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}],\"stop_reason\":\"toolUse\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"后续的话\"}],\"timestamp\":4,\"compaction_summary\":false,\"tokens_before\":0}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  // patch 改的是无关的 user 消息：基线里已有的悬空不算本 patch 的账 → 放行。
  let unrelated = @json.parse(
    "{\"target\":{\"line\":3},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"改过的后续\"}],\"timestamp\":4,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, unrelated).ok)
  // patch 删掉的正是那条 user（无关存量还在，不算增量）→ 也放行。
  let del_user = @json.parse("{\"target\":{\"line\":3},\"action\":\"delete\"}")
  let outcome = apply_patch(path, del_user catch { _ => abort("json") })
  assert_true(outcome.ok)
  // 但给悬空 call 补一个「错 id」的 result 会新增一条悬空 → 拒。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let assistant_line = file.entries[0].ref.line
  let bad_result = @json.parse(
    "{\"target\":{\"line\":" +
    assistant_line.to_string() +
    "},\"action\":\"insert_after\",\"message\":{\"role\":\"toolResult\",\"tool_call_id\":\"c9\",\"tool_name\":\"bash\",\"content\":[{\"type\":\"text\",\"text\":\"x\"}],\"is_error\":false,\"timestamp\":9}}",
  ) catch {
    _ => abort("json")
  }
  assert_false(apply_patch(path, bad_result).ok)
  remove_file(path)
}

///|
/// 真实 CLI 时序（R4 B-1″）：回合 1 落盘 → 模型 patch → 回合 2 追加**未 flush**
/// 消息 → 自动压缩（kept 含未 flush 的消息）→ persist。旧实现的尾对尾对齐
/// 在这里第一步就不等，投影丢失 —— 这条测试就是按这个形状写的。
async test "M6-replace：回合内 patch → 自动压缩（kept 含未 flush 消息）" {
  let path = session_test_path("m6-real-replace")
  remove_file(path)
  // 回合 1：一问一答落盘。
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  // 模型 patch：覆盖 assistant 的回答（A1）。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a1_line = file.entries[1].ref.line
  let patch = @json.parse(
    "{\"target\":{\"line\":" +
    a1_line.to_string() +
    "},\"action\":\"replace\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"投影后的回答\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":5}}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, patch).ok)
  // 回合 2 追加两条消息（**未 flush**），随后自动压缩：kept = 压缩前内存的
  // 后缀 [A1, U2, A2] —— 文件只有 [U1, A1]，落后 2 条。
  let u2 : @message.Message = @message.UserMsg({
    content: [@message.Text("第二问")],
    timestamp: 20,
    compaction_summary: false,
    tokens_before: 0,
  })
  let a2 : @message.Message = @message.AssistantMsg({
    content: [@message.Text("第二答")],
    stop_reason: "stop",
    error_message: None,
    usage: None,
    timestamp: 21,
  })
  let summary : @message.Message = @message.UserMsg({
    content: [@message.Text("<summary>摘要</summary>")],
    timestamp: 100,
    compaction_summary: true,
    tokens_before: 10,
  })
  let compacted : Array[@message.Message] = [
    summary,
    state.messages[1],
    u2,
    a2,
  ]
  let compacted_state = {
    ..state,
    session_path: path,
    compaction_epoch: 1,
    messages: compacted,
  }
  let (writer2, _) = writer.flush(compacted_state) catch {
    err => abort(err.to_string())
  }
  let _ = writer2
  // 回放：投影必须在 compact 记录里活着。
  let reloaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  let texts : Array[String] = []
  for message in reloaded.messages {
    texts.push(@message.contents_text(message.content()))
  }
  assert_true(texts.contains("投影后的回答"))
  assert_false(texts.contains("你好呀"))
  assert_true(texts.contains("第二问"))
  assert_true(texts.contains("第二答"))
  assert_true(texts.contains("<summary>摘要</summary>"))
  remove_file(path)
}



///|
/// 真实 CLI 时序（delete 版）：回合 1 落盘 → patch delete U1 → 追加未 flush
/// 的 U2 → 压缩 kept=[U1,A1,U2]（整份内存的后缀）。
async test "M6-delete：回合内 patch → 自动压缩，被删的不复活" {
  let path = session_test_path("m6-real-delete")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-session")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let user_line = file.entries[0].ref.line
  let del = @json.parse(
    "{\"target\":{\"line\":" +
    user_line.to_string() +
    "},\"action\":\"delete\"}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, del).ok)
  let u2 : @message.Message = @message.UserMsg({
    content: [@message.Text("第二问")],
    timestamp: 20,
    compaction_summary: false,
    tokens_before: 0,
  })
  let summary : @message.Message = @message.UserMsg({
    content: [@message.Text("<summary>摘要</summary>")],
    timestamp: 100,
    compaction_summary: true,
    tokens_before: 10,
  })
  // kept = 整份内存后缀（patch 不改内存，U1 还在内存里）。
  let compacted : Array[@message.Message] = [summary, state.messages[0], state.messages[1], u2]
  let compacted_state = {
    ..state,
    session_path: path,
    compaction_epoch: 1,
    messages: compacted,
  }
  let (writer2, _) = writer.flush(compacted_state) catch {
    err => abort(err.to_string())
  }
  let _ = writer2
  let reloaded = match load_session(path, "s-session") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  let texts : Array[String] = []
  for message in reloaded.messages {
    texts.push(@message.contents_text(message.content()))
  }
  assert_false(texts.contains("你好"))
  assert_true(texts.contains("你好呀"))
  assert_true(texts.contains("第二问"))
  remove_file(path)
}


///|
async test "Maj-2：ops 顺序预检 —— 先删后改同一条目要报错，先删后插仍合法" {
  let path = session_test_path("patch-ops-order")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"U1\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"A1\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  // [delete line2, replace line2]：replace 的目标已被前面的 op 删除 → 明确报错，
  // 不能 ok:true 后让回放静默跳过。
  let bad_order = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":2},\"action\":\"delete\"}," +
    "{\"target\":{\"line\":2},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"repl\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}" +
    "]}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, bad_order)
  assert_false(outcome.ok)
  assert_true(outcome.errors[0].contains("已被投影删除"))
  // 文件没动（预检阶段就拒了）。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(file.entries.length(), 2)
  assert_eq(file.entries[0].projected_by.length(), 0)
  // [delete line2, insert_after line2]：合法 —— 插入的是合成条目。
  let good_order = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":2},\"action\":\"delete\"}," +
    "{\"target\":{\"line\":2},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"插入的\"}],\"timestamp\":5,\"compaction_summary\":false,\"tokens_before\":0}}" +
    "]}",
  ) catch {
    _ => abort("json")
  }
  let ok_outcome = apply_patch(path, good_order)
  assert_true(ok_outcome.ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_true(file2.entries[0].deleted)
  assert_false(file2.entries[1].deleted)
  assert_eq(
    @message.contents_text(file2.entries[1].message.content()),
    "插入的",
  )
  assert_eq(validate_entries(file2.entries).length(), 0)
  remove_file(path)
}

///|
async test "m-2/m-5：链式 insert_after 紧挨合成锚；重复 delete 放行" {
  let path = session_test_path("patch-chain-insert")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"L2\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"L3\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let insert = fn(text : String, ts : Int64) -> Json {
    @json.parse(
      "{\"target\":{\"line\":2},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" +
      text +
      "\"}],\"timestamp\":" +
      ts.to_string() +
      ",\"compaction_summary\":false,\"tokens_before\":0}}",
    ) catch {
      _ => abort("json")
    }
  }
  // 同锚两条：A(P4)、B(P5) → 顺序 L2, A, B。
  assert_true(apply_patch(path, insert("A", 4)).ok)
  assert_true(apply_patch(path, insert("B", 5)).ok)
  // 以合成条目 A 为锚再插 C：应紧挨 A 之后 → L2, A, C, B, L3。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line = file.entries[1].ref.line
  let chain = @json.parse(
    "{\"target\":{\"line\":" +
    a_line.to_string() +
    ",\"op\":\"project\"},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"C\"}],\"timestamp\":6,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, chain).ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let order : Array[String] = []
  for entry in file2.entries {
    order.push(@message.contents_text(entry.message.content()))
  }
  assert_eq(order.join(","), "L2,A,C,B,L3")
  assert_eq(validate_entries(file2.entries).length(), 0)
  // 重复 delete 同一条目：幂等，放行（两条投影行都记 projected_by）。
  let del = @json.parse("{\"target\":{\"line\":2},\"action\":\"delete\"}")
  assert_true(apply_patch(path, del catch { _ => abort("json") }).ok)
  let del2 = @json.parse("{\"target\":{\"line\":2},\"action\":\"delete\"}")
  let outcome = apply_patch(path, del2 catch { _ => abort("json") })
  assert_true(outcome.ok)
  let file3 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(file3.entries[0].projected_by.length(), 2)
  remove_file(path)
}

///|
async test "m-3/m-8：严格解码 —— 未知 content type / 空 content / 浮点 line 拒绝" {
  let path = session_test_path("patch-strict")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"U1\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  // 未知 content type：宽松解码会静默丢块写出空消息（P7 探针抓到的），现在必须拒。
  let bogus = @json.parse(
    "{\"target\":{\"line\":2},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"bogus\",\"text\":\"x\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, bogus)
  assert_false(outcome.ok)
  assert_true(outcome.errors[0].contains("严格解码"))
  // 空 content：拒。
  let empty = @json.parse(
    "{\"target\":{\"line\":2},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  assert_false(apply_patch(path, empty).ok)
  // 浮点 target.line（5.9 被宽松版截成第 5 行）：拒。
  let float_line = @json.parse(
    "{\"target\":{\"line\":2.9},\"action\":\"delete\"}",
  ) catch {
    _ => abort("json")
  }
  assert_false(apply_patch(path, float_line).ok)
  // toolResult 缺 tool_call_id：拒（宽松版置空串后只会报「悬空」，文案不指因）。
  let no_id = @json.parse(
    "{\"target\":{\"line\":2},\"action\":\"insert_after\",\"message\":{\"role\":\"toolResult\",\"tool_name\":\"bash\",\"content\":[{\"type\":\"text\",\"text\":\"x\"}],\"is_error\":false,\"timestamp\":9}}",
  ) catch {
    _ => abort("json")
  }
  assert_false(apply_patch(path, no_id).ok)
  // 文件没动过。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(file.entries.length(), 1)
  assert_eq(file.entries[0].projected_by.length(), 0)
  remove_file(path)
}

///|
async test "m-7：严格解码 —— tool_call 的 id / name / arguments 任一为空或非字符串都拒，文案指向真因" {
  let path = session_test_path("patch-strict-toolcall")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"U1\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}],\"timestamp\":2}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  // 直接打严格解码：四种坏形状都必须 None。
  let cases = [
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"\",\"name\":\"bash\",\"arguments\":\"{}\"}],\"timestamp\":2}",
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c9\",\"name\":\"\",\"arguments\":\"{}\"}],\"timestamp\":2}",
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c9\",\"name\":\"bash\",\"arguments\":\"\"}],\"timestamp\":2}",
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c9\",\"name\":\"bash\",\"arguments\":{\"a\":1}}],\"timestamp\":2}",
    // 同 id 两块、第二块坏：按位置检查，不能只看第一块。
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c\",\"name\":\"bash\",\"arguments\":\"{}\"},{\"type\":\"tool_call\",\"id\":\"c\",\"name\":\"bash\",\"arguments\":\"\"}],\"timestamp\":2}",
    // name 缺字段。
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c9\",\"arguments\":\"{}\"}],\"timestamp\":2}",
  ]
  for bad in cases {
    let json = @json.parse(bad) catch { _ => abort("json") }
    if decode_message_strict(json) is Some(_) {
      abort("应当拒绝：" + bad)
    }
  }
  // 好形状照常通过（含 arguments 为空对象字符串 "{}"，这是合法的）。
  let good = @json.parse(
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}],\"timestamp\":2}",
  ) catch {
    _ => abort("json")
  }
  assert_true(decode_message_strict(good) is Some(_))
  // 走 apply_patch：被拒且文案指向 tool_call 字段，不再是笼统的「缺失或无法严格解码」。
  let patch = @json.parse(
    "{\"target\":{\"line\":2},\"action\":\"insert_after\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"\",\"name\":\"\",\"arguments\":\"\"}],\"timestamp\":9}}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, patch)
  assert_false(outcome.ok)
  let points_to_cause = outcome.errors.any(fn(e) {
    e.contains("tool_call") && e.contains("id") && e.contains("name")
  })
  if !points_to_cause {
    abort("文案不指向真因：" + outcome.errors.join(" ; "))
  }
  remove_file(path)
}

///|
async test "m-8：同一合成锚多次 insert_after 按文件顺序排（A, C, D），不反序" {
  // R4 m-8：合成锚「永不跳过」让对同一合成锚 A 先后插 C(P6)、D(P7) 得到
  // A, D, C，与注释「同锚多次插入按文件顺序排」矛盾。
  let path = session_test_path("patch-same-synthetic-anchor")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"L2\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"L3\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let insert_after = fn(line : Int, op : String, text : String, ts : Int64) -> Json {
    @json.parse(
      "{\"target\":{\"line\":" +
      line.to_string() +
      ",\"op\":\"" +
      op +
      "\"},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" +
      text +
      "\"}],\"timestamp\":" +
      ts.to_string() +
      ",\"compaction_summary\":false,\"tokens_before\":0}}",
    ) catch {
      _ => abort("json")
    }
  }
  let order_of = async fn() {
    let file = match read_transcript(path) {
      Some(file) => file
      None => abort("transcript missing")
    }
    let order : Array[String] = []
    for entry in file.entries {
      order.push(@message.contents_text(entry.message.content()))
    }
    order.join(",")
  }
  // 先在真实锚 L2 后插 A（合成，ref = {line: P4, op: project}）。
  assert_true(apply_patch(path, insert_after(2, "message", "A", 4)).ok)
  let a_line = match read_transcript(path) {
    Some(file) => file.entries[1].ref.line
    None => abort("missing")
  }
  // 对同一合成锚 A 先后插 C、D：期望 A, C, D。
  assert_true(apply_patch(path, insert_after(a_line, "project", "C", 5)).ok)
  assert_eq(order_of(), "L2,A,C,L3")
  assert_true(apply_patch(path, insert_after(a_line, "project", "D", 6)).ok)
  assert_eq(order_of(), "L2,A,C,D,L3")
  // 再以 C 为锚插 E：紧挨 C → L2, A, C, E, D, L3（R3 m-2 的链式语义不变）。
  let c_line = match read_transcript(path) {
    Some(file) => file.entries[2].ref.line
    None => abort("missing")
  }
  assert_true(apply_patch(path, insert_after(c_line, "project", "E", 7)).ok)
  assert_eq(order_of(), "L2,A,C,E,D,L3")
  // 三层链：以 E 为锚插 F。
  let e_line = match read_transcript(path) {
    Some(file) => file.entries[3].ref.line
    None => abort("missing")
  }
  assert_true(apply_patch(path, insert_after(e_line, "project", "F", 8)).ok)
  assert_eq(order_of(), "L2,A,C,E,F,D,L3")
  // 兄弟场景（R3 m-2 原用例形状）：真实锚 L2 下先有 A 再有兄弟 B，然后对 A 插 C
  // → C 紧挨 A，在 B 之前。
  let path2 = session_test_path("patch-synthetic-sibling")
  remove_file(path2)
  @fs.write_file(path2, text) catch { err => abort(err.to_string()) }
  assert_true(apply_patch(path2, insert_after(2, "message", "A", 4)).ok)
  assert_true(apply_patch(path2, insert_after(2, "message", "B", 5)).ok)
  let a2 = match read_transcript(path2) {
    Some(file) => file.entries[1].ref.line
    None => abort("missing")
  }
  assert_true(apply_patch(path2, insert_after(a2, "project", "C", 6)).ok)
  let file2 = match read_transcript(path2) {
    Some(file) => file
    None => abort("missing")
  }
  let order2 : Array[String] = []
  for entry in file2.entries {
    order2.push(@message.contents_text(entry.message.content()))
  }
  assert_eq(order2.join(","), "L2,A,C,B,L3")
  assert_eq(validate_entries(file2.entries).length(), 0)
  remove_file(path)
  remove_file(path2)
}

///|
async test "m-6：session get 输出的文件路径键是 file（存储层不再有 trace 命名）" {
  let path = session_test_path("get-file-key")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s-get\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"U1\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let json = transcript_json(file).stringify()
  assert_true(json.contains("\"session\":\"s-get\""))
  assert_true(json.contains("\"file\":\"" + path + "\""))
  assert_false(json.contains("\"trace\":"))
  remove_file(path)
}

///|
/// 输出拼接的 golden 锁：transcript_output（逐条 stringify 后手拼）与
/// transcript_json().stringify() 逐字节一致，含投影条目、空 entries、
/// model 为 null、含转义字符的文本。规划 §3.4：过滤 / 缓存两路共用这个
/// 顶层形状，任何一路偏离都立刻炸。
async test "transcript_output：与 transcript_json().stringify() 逐字节一致（golden）" {
  let path = session_test_path("transcript-output-golden")
  remove_file(path)
  // 一条普通 user + 一条被投影 replace 的 assistant（含引号与换行转义）。
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s-golden\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"含\\\"引号\\\"与\\n换行\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"A1\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}\n" +
    "{\"op\":\"project\",\"target\":{\"line\":2},\"action\":\"replace\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"A1改\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2},\"ts\":9,\"by\":\"agent\",\"reason\":\"测试\"}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  // 有条目（含投影痕迹 + 转义字符）：两条路径逐字节一致。
  let lines : Array[String] = []
  for entry in file.entries {
    lines.push(transcript_entry_json(entry).stringify())
  }
  assert_eq(transcript_output(file, lines), transcript_json(file).stringify())
  // 空 entries 同形。
  let empty_path = session_test_path("transcript-output-golden-empty")
  remove_file(empty_path)
  let empty_text = "{\"type\":\"session\",\"version\":3,\"id\":\"s-golden\",\"timestamp\":\"t\",\"cwd\":\".\"}\n"
  @fs.write_file(empty_path, empty_text) catch {
    err => abort(err.to_string())
  }
  let empty_file = match read_transcript(empty_path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(
    transcript_output(empty_file, []),
    transcript_json(empty_file).stringify(),
  )
  assert_true(transcript_output(empty_file, []).contains("\"entries\":[]"))
  remove_file(path)
  remove_file(empty_path)
}

///|
/// R5-m1（B4）：insert_after 的锚落在被摘要吞掉的历史上 —— 插入随摘要失效，
/// 但必须置 dropped 提醒（原先静默丢弃，stderr 无任何输出）。
async test "R5-m1：被摘要吞掉的 insert_after 置 dropped 提醒，不再静默" {
  let path = session_test_path("r5m1-swallowed-insert")
  remove_file(path)
  // 回合 1：[U1("你好"), A1("你好呀")] 落盘。
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-r5m1")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let _ = writer
  // patch：insert_after U1（U1 在压缩时会被摘要吞掉）。
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let u1_line = file.entries[0].ref.line
  let insert = @json.parse(
    "{\"target\":{\"line\":" +
    u1_line.to_string() +
    ",\"op\":\"message\"},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"插入的话\"}],\"timestamp\":6,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, insert).ok)
  // 压缩形状：kept = [A1, U2]，U1（连同它的插入）落在摘要吞掉的区域。
  let u2 : @message.Message = @message.UserMsg({
    content: [@message.Text("第二问")],
    timestamp: 20,
    compaction_summary: false,
    tokens_before: 0,
  })
  let summary : @message.Message = @message.UserMsg({
    content: [@message.Text("<summary>摘要</summary>")],
    timestamp: 100,
    compaction_summary: true,
    tokens_before: 10,
  })
  let messages : Array[@message.Message] = [summary, state.messages[1], u2]
  let outcome = projection_merge(path, messages)
  // 插入确实不在结果里（锚被吞掉，插入随摘要失效），但 dropped 提醒必须给出。
  let texts : Array[String] = []
  for message in outcome.messages {
    texts.push(@message.contents_text(message.content()))
  }
  assert_false(texts.contains("插入的话"))
  assert_true(outcome.dropped)
  assert_false(outcome.unmerged)
  // 内容仍是 [summary, A1, U2]。
  assert_eq(outcome.messages.length(), 3)
  assert_true(texts.contains("<summary>摘要</summary>"))
  assert_true(texts.contains("你好呀"))
  assert_true(texts.contains("第二问"))
  remove_file(path)
}

///|
/// R5-m2（B10）：resume 已携带旧投影（replace A1），文件里又多了本回合没进
/// 内存的新投影（replace A2）→ compact 时新投影被合并进压缩结果，
/// 不再只剩一条「未能合并」告警。
async test "R5-m2：resume 带旧投影 + 文件新增投影 → compact 合并新投影" {
  let path = session_test_path("r5m2-resume-new-patch")
  remove_file(path)
  // 回合 1：[U1, A1] 落盘；patch replace A1（resume 时已进内存的旧投影）。
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-r5m2")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a1_line = file.entries[1].ref.line
  let patch_a1 = @json.parse(
    "{\"target\":{\"line\":" +
    a1_line.to_string() +
    "},\"action\":\"replace\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"投影后的回答\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":5}}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, patch_a1).ok)
  // 回合 2：追加 [U2, A2] 落盘；文件原始历史 = [U1, A1, U2, A2]。
  let u2 : @message.Message = @message.UserMsg({
    content: [@message.Text("第二问")],
    timestamp: 20,
    compaction_summary: false,
    tokens_before: 0,
  })
  let a2 : @message.Message = @message.AssistantMsg({
    content: [@message.Text("第二答")],
    stop_reason: "stop",
    error_message: None,
    usage: None,
    timestamp: 21,
  })
  let turn2 = {
    ..state,
    messages: [state.messages[0], state.messages[1], u2, a2],
  }
  let (writer, _) = writer.flush(turn2) catch {
    err => abort(err.to_string())
  }
  // resume 形状：内存 = 投影后视图（携带旧投影 A1'，A2 还是原始内容）。
  let resumed = match load_session(path, "s-r5m2") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  assert_eq(
    @message.contents_text(resumed.messages[1].content()),
    "投影后的回答",
  )
  assert_eq(@message.contents_text(resumed.messages[3].content()), "第二答")
  // 本回合新 patch：replace A2 —— 只写文件（另一进程 / CLI 的形状），内存不带。
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a2_line = file2.entries[3].ref.line
  let patch_a2 = @json.parse(
    "{\"target\":{\"line\":" +
    a2_line.to_string() +
    "},\"action\":\"replace\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"新投影的第二答\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":21}}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, patch_a2).ok)
  // 自动压缩：kept = resume 后内存的后缀 [U1, A1', U2, A2]。
  let summary : @message.Message = @message.UserMsg({
    content: [@message.Text("<summary>摘要</summary>")],
    timestamp: 100,
    compaction_summary: true,
    tokens_before: 10,
  })
  let compacted : Array[@message.Message] = [summary]
  for message in resumed.messages {
    compacted.push(message)
  }
  let compacted_state = {
    ..turn2,
    session_path: path,
    compaction_epoch: 1,
    messages: compacted,
  }
  // 合并判定：新投影应当被合并（unmerged=false，dropped=false）。
  let outcome = projection_merge(path, compacted)
  assert_false(outcome.unmerged)
  assert_false(outcome.dropped)
  let (writer2, _) = writer.flush(compacted_state) catch {
    err => abort(err.to_string())
  }
  let _ = writer2
  // 回放：A2 的新投影活着，旧 A2 不复活；旧投影 A1' 也还在。
  let reloaded = match load_session(path, "s-r5m2") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  let texts : Array[String] = []
  for message in reloaded.messages {
    texts.push(@message.contents_text(message.content()))
  }
  assert_true(texts.contains("新投影的第二答"))
  assert_false(texts.contains("第二答"))
  assert_true(texts.contains("投影后的回答"))
  assert_true(texts.contains("第二问"))
  assert_true(texts.contains("<summary>摘要</summary>"))
  remove_file(path)
}

///|
/// R5-m3（C1–C3）：真实锚的后代子树要整段跳过 —— 链式 / 交叉插入后，
/// 新插入排在**整棵子树**之后，不再插进祖节点和孙节点中间。
async test "R5-m3：链式 insert_after 跳过整棵后代子树（C1/C2/C3）" {
  // C1：L2→A，A→B，再 L2→C → L2,A,B,C（原先 L2,A,C,B：C 插进 A、B 中间）。
  let path = session_test_path("r5m3-chain-c1")
  remove_file(path)
  let base = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"L2\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"L3\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}"
  @fs.write_file(path, base) catch {
    err => abort(err.to_string())
  }
  let insert_at = fn(line : Int, op : String, text : String, ts : Int64) -> Json {
    @json.parse(
      "{\"target\":{\"line\":" +
      line.to_string() +
      ",\"op\":\"" +
      op +
      "\"},\"action\":\"insert_after\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" +
      text +
      "\"}],\"timestamp\":" +
      ts.to_string() +
      ",\"compaction_summary\":false,\"tokens_before\":0}}",
    ) catch {
      _ => abort("json")
    }
  }
  let order_of = async fn() -> Array[String] {
    let file = match read_transcript(path) {
      Some(file) => file
      None => abort("transcript missing")
    }
    let order : Array[String] = []
    for entry in file.entries {
      order.push(@message.contents_text(entry.message.content()))
    }
    order
  }
  // L2 在第 2 行。
  assert_true(apply_patch(path, insert_at(2, "message", "A", 3)).ok)
  let file_a = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line = file_a.entries[1].ref.line
  assert_true(apply_patch(path, insert_at(a_line, "project", "B", 4)).ok)
  assert_true(apply_patch(path, insert_at(2, "message", "C", 5)).ok)
  let order1 = order_of()
  assert_eq(order1.join(","), "L2,A,B,C,L3")
  remove_file(path)
  // C2：A 下已有 C→E→F，再对 A 插 G → L2,A,C,E,F,G（原先 G 插在 C、E 中间）。
  @fs.write_file(path, base) catch {
    err => abort(err.to_string())
  }
  assert_true(apply_patch(path, insert_at(2, "message", "A", 3)).ok)
  let file_a2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line2 = file_a2.entries[1].ref.line
  assert_true(apply_patch(path, insert_at(a_line2, "project", "C", 4)).ok)
  let file_c = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let c_line = file_c.entries[2].ref.line
  assert_true(apply_patch(path, insert_at(c_line, "project", "E", 5)).ok)
  let file_e = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let e_line = file_e.entries[3].ref.line
  assert_true(apply_patch(path, insert_at(e_line, "project", "F", 6)).ok)
  assert_true(apply_patch(path, insert_at(a_line2, "project", "G", 7)).ok)
  let order2 = order_of()
  assert_eq(order2.join(","), "L2,A,C,E,F,G,L3")
  remove_file(path)
  // C3：A→B→C 再对 A 插 D → L2,A,B,C,D（原先 D 插在 B、C 中间）。
  @fs.write_file(path, base) catch {
    err => abort(err.to_string())
  }
  assert_true(apply_patch(path, insert_at(2, "message", "A", 3)).ok)
  let file_a3 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line3 = file_a3.entries[1].ref.line
  assert_true(apply_patch(path, insert_at(a_line3, "project", "B", 4)).ok)
  let file_b = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let b_line = file_b.entries[2].ref.line
  assert_true(apply_patch(path, insert_at(b_line, "project", "C", 5)).ok)
  assert_true(apply_patch(path, insert_at(a_line3, "project", "D", 6)).ok)
  let order3 = order_of()
  assert_eq(order3.join(","), "L2,A,B,C,D,L3")
  remove_file(path)
}

///|
/// R5-m4：严格解码对 system / developer 不再回落宽松分支 —— content 数组里
/// 混进未知块整个拒绝（原先静默放行、文本变空）；可识别块照常收。
async test "R5-m4：system/developer 严格解码拒绝未知 content 块" {
  let sys_with = fn(content_json : String) -> Json {
    @json.parse(
      "{\"role\":\"system\",\"content\":" +
      content_json +
      ",\"timestamp\":1}",
    ) catch {
      _ => abort("json")
    }
  }
  let dev_with = fn(content_json : String) -> Json {
    @json.parse(
      "{\"role\":\"developer\",\"content\":" +
      content_json +
      ",\"timestamp\":1}",
    ) catch {
      _ => abort("json")
    }
  }
  // 未知块：拒（宽松分支此前返回 Some 且文本为空 —— R5-m4 的探针形状）。
  assert_true(decode_message_strict(sys_with("[{\"type\":\"text\",\"text\":\"keep\"},{\"type\":\"bogus\",\"text\":\"x\"}]")) is None)
  assert_true(decode_message_strict(dev_with("[{\"type\":\"text\",\"text\":\"keep\"},{\"type\":\"bogus\",\"text\":\"x\"}]")) is None)
  // 全是可识别块：收，文本拼进 content。
  let valid = decode_message_strict(sys_with("[{\"type\":\"text\",\"text\":\"保留\"},{\"type\":\"text\",\"text\":\"两段\"}]"))
  assert_true(valid is Some(_))
  match valid {
    // SystemMsg 的文本在 part.content（content() 对 system 返回空数组）。
    Some(msg) => assert_eq(msg.text(), "保留 两段")
    None => abort("unreachable")
  }
  // 规范形状（字符串 content）不受影响。
  let canonical = decode_message_strict(sys_with("\"你是助手\""))
  match canonical {
    Some(msg) => assert_eq(msg.text(), "你是助手")
    None => abort("unreachable")
  }
  // 缺 content：空串放行（与宽松语义一致）。
  let missing = decode_message_strict(
    @json.parse("{\"role\":\"system\",\"timestamp\":1}") catch {
      _ => abort("json")
    },
  )
  assert_true(missing is Some(_))
}

///|
/// R6-m3：system / developer 严格解码余留的两个宽松点 —— content 既非字符串
/// 也非数组（修前接受为空串）、数组里已知非文本块（tool_call / image /
/// thinking，修前字符串化进 content）。
async test "R6-m3：system 严格解码拒绝非字符串 content 与非文本块" {
  let sys_with = fn(content_json : String) -> Json {
    @json.parse(
      "{\"role\":\"system\",\"content\":" +
      content_json +
      ",\"timestamp\":1}",
    ) catch {
      _ => abort("json")
    }
  }
  let dev_with = fn(content_json : String) -> Json {
    @json.parse(
      "{\"role\":\"developer\",\"content\":" +
      content_json +
      ",\"timestamp\":1}",
    ) catch {
      _ => abort("json")
    }
  }
  // 非字符串非数组：42 / null / 对象 → 拒（修前被 decode_contents_strict 的
  // 缺省 Some([]) 当成空串放行）。
  assert_true(decode_message_strict(sys_with("42")) is None)
  assert_true(decode_message_strict(sys_with("null")) is None)
  assert_true(decode_message_strict(dev_with("{\"bogus\":true}")) is None)
  // 数组里已知非文本块：拒（修前字符串化成「[调用 foo]」/「[image]」）。
  assert_true(decode_message_strict(sys_with("[{\"type\":\"tool_call\",\"id\":\"t1\",\"name\":\"foo\",\"arguments\":\"{}\"}]")) is None)
  assert_true(decode_message_strict(dev_with("[{\"type\":\"image\",\"url\":\"https://x\"}]")) is None)
  assert_true(decode_message_strict(sys_with("[{\"type\":\"thinking\",\"text\":\"嗯\"}]")) is None)
  // 混进非文本块的一整个拒：不收剩下的 text。
  assert_true(decode_message_strict(sys_with("[{\"type\":\"text\",\"text\":\"保留\"},{\"type\":\"image\",\"url\":\"u\"}]")) is None)
  // 空 content 数组与缺失一致：空串放行。
  assert_true(decode_message_strict(sys_with("[]")) is Some(_))
}

///|
/// 严格解码补块字段检查（规划 §4.6.3 既有缺口）：text / thinking 块的
/// text、image 块的 url 必须是非空字符串 —— 宽松解码会静默解成空串，
/// 否则 `delete /content/0/text` 会成功并留下空文本块，与「严格解码」的
/// 承诺相悖（修前红 / 修后绿的关键用例）。
async test "m-块字段：严格解码拒绝缺 text/url 的块，整条 replace 同拒" {
  let path = session_test_path("strict-block-field")
  remove_file(path)
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"L2\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
  // 单元：decode_message_strict 直接拒绝四类坏块。
  let cases = [
    // text 块缺 text
    "{\"role\":\"user\",\"content\":[{\"type\":\"text\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}",
    // text 块 text 空串
    "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}",
    // thinking 块缺 text（同 id/位置无关，按位置逐块查）
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"},{\"type\":\"thinking\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}",
    // image 块缺 url
    "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"看图\"},{\"type\":\"image\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}",
    // image 块 url 空串
    "{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"url\":\"\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}",
  ]
  for bad in cases {
    let json = @json.parse(bad) catch { _ => abort("json") }
    if decode_message_strict(json) is Some(_) {
      abort("应当拒绝：" + bad)
    }
  }
  // 好形状照常通过（text / thinking / image 全字段）。
  let good = @json.parse(
    "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"thinking\",\"text\":\"嗯\"},{\"type\":\"image\",\"url\":\"https://x/y.png\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}",
  ) catch {
    _ => abort("json")
  }
  assert_true(decode_message_strict(good) is Some(_))
  // 端到端：整条 replace 携带缺 text 的块 → 拒，文件不动，文案指向块字段。
  let patch = @json.parse(
    "{\"target\":{\"line\":2},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\"}],\"timestamp\":3,\"compaction_summary\":false,\"tokens_before\":0},\"by\":\"agent\",\"reason\":\"测试\"}",
  ) catch {
    _ => abort("json")
  }
  let outcome = apply_patch(path, patch)
  assert_false(outcome.ok)
  assert_eq(outcome.written, false)
  let points_to_cause = outcome.errors.any(fn(e) {
    e.contains("text") && e.contains("非空字符串")
  })
  if !points_to_cause {
    abort("文案不指向真因：" + outcome.errors.join(" ; "))
  }
  remove_file(path)
}

// ─── 功能②：字段级寻址（target.path × replace / delete / insert_after）──────

///|
/// 写一份自定 JSONL 夹具（header + 若干记录行）。
async fn write_session_file(
  path : String,
  records : Array[String],
) -> Unit {
  let mut text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n"
  for record in records {
    text = text + record + "\n"
  }
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
}

///|
/// user 消息记录行（测试夹具用）。
fn user_record(text : String, ts : Int) -> String {
  "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" +
  text +
  "\"}],\"timestamp\":" +
  ts.to_string() +
  ",\"compaction_summary\":false,\"tokens_before\":0}}"
}

///|
/// 字段级 op 的 patch JSON（测试夹具用）。
fn field_patch(
  line : Int,
  action : String,
  path : String,
  value_json : String,
) -> Json {
  let value_part = if value_json.is_empty() {
    ""
  } else {
    ",\"value\":" + value_json
  }
  @json.parse(
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"" +
    action +
    "\",\"path\":\"" +
    path +
    "\"" +
    value_part +
    ",\"by\":\"agent\",\"reason\":\"测试\"}",
  ) catch {
    _ => abort("field patch json broken")
  }
}

///|
async test "field replace：/content/0/text 落整条 replace 投影 + field 审计" {
  let path = session_test_path("field-replace-basic")
  remove_file(path)
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-field")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let before = @utf8.decode_lossy(
    (@fs.read_file(path) catch { _ => abort("missing") }).binary(),
  )
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a1_line = file.entries[1].ref.line
  let outcome = apply_patch(
    path,
    field_patch(a1_line, "replace", "/content/0/text", "\"改过的文本\""),
  )
  assert_true(outcome.ok)
  // append-only：历史行字节不动。
  let after = @utf8.decode_lossy(
    (@fs.read_file(path) catch { _ => abort("missing") }).binary(),
  )
  assert_true(after.has_prefix(before))
  // 回放：A1 文本变了，projected_by 有记录。
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(file2.entries[1].projected_by.length(), 1)
  assert_eq(
    @message.contents_text(file2.entries[1].message.content()),
    "改过的文本",
  )
  // 记录行含 field:{action, path, value}（action 原词、原样 path）。
  assert_true(
    after.contains(
      "\"field\":{\"action\":\"replace\",\"path\":\"/content/0/text\",\"value\":\"改过的文本\"}",
    ),
  )
  let _ = writer
  remove_file(path)
}

///|
async test "field delete：数组左移 / 删空 content 拒 / tool_call_id 拒 / 删空块字段拒" {
  let path = session_test_path("field-delete-matrix")
  remove_file(path)
  write_session_file(path, [
    user_record("问题", 1),
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"说明\"},{\"type\":\"thinking\",\"text\":\"想想\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2,\"cost_total\":0.0},\"timestamp\":2}}",
    "{\"op\":\"message\",\"message\":{\"role\":\"toolResult\",\"tool_call_id\":\"c1\",\"tool_name\":\"read\",\"content\":[{\"type\":\"text\",\"text\":\"结果\"}],\"is_error\":false,\"timestamp\":3}}",
  ])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line = file.entries[1].ref.line
  let r_line = file.entries[2].ref.line
  // delete /content/1（thinking 块）→ 数组左移，thinking 消失。
  assert_true(apply_patch(path, field_patch(a_line, "delete", "/content/1", "")).ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  match file2.entries[1].message {
    @message.AssistantMsg(part) =>
      assert_eq(part.content.length(), 1)
    _ => abort("not assistant")
  }
  // 删空 content：改写后消息无法严格解码 → 拒，文件不动。
  let empty_outcome = apply_patch(
    path,
    field_patch(a_line, "delete", "/content/0", ""),
  )
  assert_false(empty_outcome.ok)
  assert_eq(empty_outcome.written, false)
  assert_true(empty_outcome.errors[0].contains("无法严格解码"))
  // delete /tool_call_id：toolResult 缺 id 无法严格解码 → 拒。
  let id_outcome = apply_patch(
    path,
    field_patch(r_line, "delete", "/tool_call_id", ""),
  )
  assert_false(id_outcome.ok)
  assert_true(id_outcome.errors[0].contains("无法严格解码"))
  // 删掉块内 text：留下 {"type":"text"} 空块 → 严格块字段检查拒（commit 4 规则）。
  let block_outcome = apply_patch(
    path,
    field_patch(a_line, "delete", "/content/0/text", ""),
  )
  assert_false(block_outcome.ok)
  assert_true(block_outcome.errors[0].contains("无法严格解码"))
  remove_file(path)
}

///|
async test "field insert_after：数组追加 / 中间插入 / 对象新键 / 已存在键拒" {
  let path = session_test_path("field-insert-matrix")
  remove_file(path)
  write_session_file(path, [
    user_record("问题", 1),
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"说明\"},{\"type\":\"thinking\",\"text\":\"想想\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2,\"cost_total\":0.0},\"timestamp\":2}}",
  ])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line = file.entries[1].ref.line
  // insert_after /content/- → 追加末尾。
  assert_true(
    apply_patch(
      path,
      field_patch(a_line, "insert_after", "/content/-", "{\"type\":\"text\",\"text\":\"补充\"}"),
    ).ok,
  )
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  match file2.entries[1].message {
    @message.AssistantMsg(part) => {
      assert_eq(part.content.length(), 3)
      assert_eq(
        @message.contents_text([part.content[2]]),
        "补充",
      )
    }
    _ => abort("not assistant")
  }
  // insert_after /content/0 → 新块落 1，右侧右移。
  assert_true(
    apply_patch(
      path,
      field_patch(a_line, "insert_after", "/content/0", "{\"type\":\"text\",\"text\":\"插队\"}"),
    ).ok,
  )
  let file3 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  match file3.entries[1].message {
    @message.AssistantMsg(part) => {
      assert_eq(part.content.length(), 4)
      assert_eq(
        @message.contents_text([part.content[1]]),
        "插队",
      )
    }
    _ => abort("not assistant")
  }
  // 对象新键：/usage/cost_display（usage 是对象）→ 落盘成功。
  assert_true(
    apply_patch(
      path,
      field_patch(a_line, "insert_after", "/usage/cost_display", "\"~0.01\""),
    ).ok,
  )
  // 已存在键 → 拒：覆盖请用 replace。
  let dup = apply_patch(path, field_patch(a_line, "insert_after", "/stop_reason", "\"length\""))
  assert_false(dup.ok)
  assert_true(dup.errors[0].contains("/stop_reason 已存在；覆盖请用 replace"))
  remove_file(path)
}

///|
async test "field replace：类型不符精确文案；旧值 null 放任意类型" {
  let path = session_test_path("field-type-matrix")
  remove_file(path)
  write_session_file(path, [
    user_record("问题", 1),
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"答\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}",
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"答二\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":3}}",
  ])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a_line = file.entries[1].ref.line
  // text 字段给 number：精确文案。
  let mismatch = apply_patch(path, field_patch(a_line, "replace", "/content/0/text", "42"))
  assert_false(mismatch.ok)
  assert_eq(
    mismatch.errors[0],
    "/content/0/text 值类型不符（现值 string，给了 number）",
  )
  // 旧值 null（error_message）：任意类型放行（给 string / number 都行）。
  // 两条助手消息的 error_message 都为 null：replace 后旧值不再悬空，
  // 所以第二条换一条消息（replace_type_ok：非 null 旧值须新旧同型）。
  assert_true(
    apply_patch(path, field_patch(a_line, "replace", "/error_message", "\"出错了\"")).ok,
  )
  let a2_line = file.entries[2].ref.line
  assert_true(
    apply_patch(path, field_patch(a2_line, "replace", "/error_message", "7")).ok,
  )
  // number 字段给 string：拒。
  let ts_bad = apply_patch(path, field_patch(a_line, "replace", "/timestamp", "\"昨天\""))
  assert_false(ts_bad.ok)
  assert_true(ts_bad.errors[0].contains("值类型不符（现值 number，给了 string）"))
  remove_file(path)
}

///|
async test "field 约束：/role 拒；空 path / 无斜杠 / 非法转义拒；载荷互斥拒" {
  let path = session_test_path("field-constraints")
  remove_file(path)
  write_session_file(path, [user_record("问题", 1)])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let line = file.entries[0].ref.line
  // /role：判别字段。
  let role = apply_patch(path, field_patch(line, "replace", "/role", "\"assistant\""))
  assert_false(role.ok)
  assert_true(role.errors[0].contains("role 是消息判别字段；要换整条消息请不带 path"))
  // path 空串。
  let blank = apply_patch(path, field_patch(line, "replace", "", "\"x\""))
  assert_false(blank.ok)
  assert_true(blank.errors[0].contains("path 不能为空串"))
  // 无斜杠开头。
  let noslash = apply_patch(path, field_patch(line, "replace", "content/0", "\"x\""))
  assert_false(noslash.ok)
  assert_true(noslash.errors[0].contains("不是合法 JSON Pointer"))
  // 非法转义 ~2。
  let tilde = apply_patch(path, field_patch(line, "replace", "/content~2", "\"x\""))
  assert_false(tilde.ok)
  assert_true(tilde.errors[0].contains("不是合法 JSON Pointer"))
  // path 与 message 并存。
  let both = @json.parse(
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"replace\",\"path\":\"/content/0/text\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"x\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  let both_outcome = apply_patch(path, both)
  assert_false(both_outcome.ok)
  assert_true(both_outcome.errors[0].contains("path 与 message 二选一"))
  // 不带 path 时给 value。
  let stray = @json.parse(
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"replace\",\"value\":\"x\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"x\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}",
  ) catch {
    _ => abort("json")
  }
  let stray_outcome = apply_patch(path, stray)
  assert_false(stray_outcome.ok)
  assert_true(stray_outcome.errors[0].contains("不带 path 时不需要 value"))
  // delete 带 value。
  let del_value = apply_patch(
    path,
    field_patch(line, "delete", "/compaction_summary", "false"),
  )
  assert_false(del_value.ok)
  assert_true(del_value.errors[0].contains("delete 不带 value"))
  remove_file(path)
}

///|
async test "field ops 叠加：同条目两条 field op 累计；与整条 delete 的顺序预检" {
  let path = session_test_path("field-ops-stacking")
  remove_file(path)
  write_session_file(path, [
    user_record("初版", 1),
    // 第二条消息是为了让后面的「整条 delete」有可存活目标：全部删空会校验拒。
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"回\"}],\"stop_reason\":\"stop\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}",
  ])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let line = file.entries[0].ref.line
  // 两条 field op 同一条目：终态 = 最后一条；两条记录的 message 为累计值。
  let stacked = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"replace\",\"path\":\"/content/0/text\",\"value\":\"第二版\"}," +
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"insert_after\",\"path\":\"/content/-\",\"value\":{\"type\":\"text\",\"text\":\"附注\"}}]," +
    "\"by\":\"agent\",\"reason\":\"叠加\"}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, stacked).ok)
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(
    @message.contents_text(file2.entries[0].message.content()),
    // contents_text 把多块文本以空格相连（replace 改首块 + insert 追加尾块）。
    "第二版 附注",
  )
  assert_eq(file2.entries[0].projected_by.length(), 2)
  // [整条 delete L, field-* L]：field 落盘是 replace，顺序错误。
  let del_first = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"delete\"}," +
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"replace\",\"path\":\"/content/0/text\",\"value\":\"x\"}]," +
    "\"by\":\"agent\",\"reason\":\"顺序\"}",
  ) catch {
    _ => abort("json")
  }
  let del_first_outcome = apply_patch(path, del_first)
  assert_false(del_first_outcome.ok)
  assert_true(del_first_outcome.errors[0].contains("已被投影删除"))
  // [field-* L, 整条 delete L]：先改后删，放行。
  let field_then_del = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"replace\",\"path\":\"/content/0/text\",\"value\":\"临终遗言\"}," +
    "{\"target\":{\"line\":" +
    line.to_string() +
    "},\"action\":\"delete\"}]," +
    "\"by\":\"agent\",\"reason\":\"先改后删\"}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, field_then_del).ok)
  let file3 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_true(file3.entries[0].deleted)
  // 第二条消息存活（「全部被删」校验拒的前提就是留有可存活目标）。
  assert_false(file3.entries[1].deleted)
  remove_file(path)
}

///|
async test "field 做差：改 call id 悬空拒；同 ops 内对调两个 tool_call_id 放行" {
  let path = session_test_path("field-dangling")
  remove_file(path)
  write_session_file(path, [
    "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"},{\"type\":\"tool_call\",\"id\":\"c2\",\"name\":\"ls\",\"arguments\":\"{}\"}],\"stop_reason\":\"tool_use\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}",
    "{\"op\":\"message\",\"message\":{\"role\":\"toolResult\",\"tool_call_id\":\"c1\",\"tool_name\":\"read\",\"content\":[{\"type\":\"text\",\"text\":\"r1\"}],\"is_error\":false,\"timestamp\":3}}",
    "{\"op\":\"message\",\"message\":{\"role\":\"toolResult\",\"tool_call_id\":\"c2\",\"tool_name\":\"ls\",\"content\":[{\"type\":\"text\",\"text\":\"r2\"}],\"is_error\":false,\"timestamp\":4}}",
  ])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let call_line = file.entries[0].ref.line
  let r1_line = file.entries[1].ref.line
  let r2_line = file.entries[2].ref.line
  // 把 c1 改名 c9：call c1 悬空 → 做差拒（严格解码放行非空 id，做差兜底）。
  let dangling = apply_patch(
    path,
    field_patch(call_line, "replace", "/content/0/id", "\"c9\""),
  )
  assert_false(dangling.ok)
  assert_true(dangling.errors[0].contains("tool call"))
  // 同一 ops[] 内对调两个 toolResult 的 tool_call_id：终态无悬空 → 放行。
  let swap = @json.parse(
    "{\"ops\":[" +
    "{\"target\":{\"line\":" +
    r1_line.to_string() +
    "},\"action\":\"replace\",\"path\":\"/tool_call_id\",\"value\":\"c2\"}," +
    "{\"target\":{\"line\":" +
    r2_line.to_string() +
    "},\"action\":\"replace\",\"path\":\"/tool_call_id\",\"value\":\"c1\"}]," +
    "\"by\":\"agent\",\"reason\":\"对调\"}",
  ) catch {
    _ => abort("json")
  }
  assert_true(apply_patch(path, swap).ok)
  remove_file(path)
}

///|
async test "field 前向兼容：去掉 field 键的记录被旧回放逻辑应用后结果相同" {
  let path = session_test_path("field-forward-compat")
  remove_file(path)
  write_session_file(path, [user_record("初版", 1)])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let line = file.entries[0].ref.line
  assert_true(
    apply_patch(path, field_patch(line, "replace", "/content/0/text", "\"新版\"")).ok,
  )
  let before_text = @utf8.decode_lossy(
    (@fs.read_file(path) catch { _ => abort("missing") }).binary(),
  )
  // 取最后一行（投影记录），模拟旧二进制：忽略 field 键。
  let raw_lines : Array[String] = []
  for raw in before_text.split("\n") {
    let owned = raw.to_owned()
    if !owned.is_empty() {
      raw_lines.push(owned)
    }
  }
  let record_line = raw_lines[raw_lines.length() - 1]
  let record = @json.parse(record_line) catch { _ => abort("record json") }
  match record {
    Object(map) => map.remove("field")
    _ => abort("record not object")
  }
  // 同前缀 + 无 field 的记录行 → 回放结果一致。
  let mut prefix = ""
  let mut index = 0
  while index < raw_lines.length() - 1 {
    prefix = prefix + raw_lines[index] + "\n"
    index = index + 1
  }
  let path2 = session_test_path("field-forward-compat-old")
  remove_file(path2)
  @fs.write_file(path2, prefix + record.stringify() + "\n") catch {
    err => abort(err.to_string())
  }
  let old_view = match read_transcript(path2) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let new_view = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  assert_eq(
    @message.contents_text(old_view.entries[0].message.content()),
    @message.contents_text(new_view.entries[0].message.content()),
  )
  assert_eq(old_view.entries[0].projected_by, new_view.entries[0].projected_by)
  remove_file(path)
  remove_file(path2)
}

///|
async test "field R7-m2：同条目两次 field replace → compact 合并不误告警" {
  let path = session_test_path("field-r7m2")
  remove_file(path)
  // 回合 1：[U1, A1] 落盘；field replace A1（resume 时已进内存的旧投影）。
  let state = session_state_after_turn()
  let writer = SessionWriter::new(path, "s-field-r7m2")
  let (writer, _) = writer.flush(state) catch {
    err => abort(err.to_string())
  }
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a1_line = file.entries[1].ref.line
  assert_true(
    apply_patch(
      path,
      field_patch(a1_line, "replace", "/content/0/text", "\"一改\""),
    ).ok,
  )
  // 回合 2：追加 [U2, A2]。
  let u2 : @message.Message = @message.UserMsg({
    content: [@message.Text("第二问")],
    timestamp: 20,
    compaction_summary: false,
    tokens_before: 0,
  })
  let a2 : @message.Message = @message.AssistantMsg({
    content: [@message.Text("第二答")],
    stop_reason: "stop",
    error_message: None,
    usage: None,
    timestamp: 21,
  })
  let turn2 = {
    ..state,
    messages: [state.messages[0], state.messages[1], u2, a2],
  }
  let (writer, _) = writer.flush(turn2) catch {
    err => abort(err.to_string())
  }
  // resume：内存 = 投影后视图（A1 = 一改）。
  let resumed = match load_session(path, "s-field-r7m2") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  assert_eq(@message.contents_text(resumed.messages[1].content()), "一改")
  // 对同一条目再 field replace（本回合只写文件，内存不带）。
  let file2 = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  let a1_line2 = file2.entries[1].ref.line
  assert_eq(a1_line2, a1_line)
  assert_true(
    apply_patch(
      path,
      field_patch(a1_line2, "replace", "/content/0/text", "\"二改\""),
    ).ok,
  )
  // 压缩形状：kept = resume 后内存的后缀。合并判定：两次 field replace
  // 都是 slot_same 认得的 replace 记录 → 不误告警。
  let summary : @message.Message = @message.UserMsg({
    content: [@message.Text("<summary>摘要</summary>")],
    timestamp: 100,
    compaction_summary: true,
    tokens_before: 10,
  })
  let compacted : Array[@message.Message] = [summary]
  for message in resumed.messages {
    compacted.push(message)
  }
  let outcome = projection_merge(path, compacted)
  assert_false(outcome.unmerged)
  assert_false(outcome.dropped)
  let compacted_state = {
    ..turn2,
    session_path: path,
    compaction_epoch: 1,
    messages: outcome.messages,
  }
  let (writer2, _) = writer.flush(compacted_state) catch {
    err => abort(err.to_string())
  }
  let _ = writer2
  // 回放：最新字段级投影活着（二改），旧的两版都不复活。
  let reloaded = match load_session(path, "s-field-r7m2") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  let texts : Array[String] = []
  for message in reloaded.messages {
    texts.push(@message.contents_text(message.content()))
  }
  assert_true(texts.contains("二改"))
  assert_false(texts.contains("一改"))
  assert_false(texts.contains("你好呀"))
  remove_file(path)
}

///|
async test "§5.9 轻量回放：轨迹行 / 装载段跳过，transcript 与完整回放同果" {
  let path = session_test_path("light-replay-mixed")
  remove_file(path)
  write_session_file(path, [
    // 轨迹行（自产键序，行首 {"op":"add"}）——前缀预判整行跳过。
    "{\"op\":\"add\",\"seq\":1,\"node\":{\"id\":\"n1\",\"kind\":\"turn_start\",\"status\":\"ok\"}}",
    // 前导空格变体：前缀预判接不住，靠 op 判断兜底。
    " {\"op\":\"close\",\"id\":\"n1\",\"status\":\"ok\",\"ended_at\":9}",
    // 装载段：transcript 不消费。
    "{\"op\":\"prompt.init\",\"system_prompt\":\"你是助手\",\"cwd\":\".\"}",
    "{\"op\":\"tools.changed\",\"tools\":[]}",
    user_record("问题", 1),
    "{\"op\":\"model.init\",\"provider\":\"demo\",\"model_id\":\"demo-1\",\"thinking_level\":\"high\",\"reasoning\":true,\"context_window\":1000}",
    "{\"op\":\"project\",\"target\":{\"line\":6},\"action\":\"replace\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"改\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0},\"ts\":1,\"by\":\"agent\",\"reason\":\"测试\"}",
  ])
  let file = match read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  // 轨迹 / 装载段行没有产生条目；message 与投影照常生效。
  assert_eq(file.entries.length(), 1)
  assert_eq(file.entries[0].ref.line, 6)
  assert_eq(file.entries[0].projected_by, [8])
  assert_eq(@message.contents_text(file.entries[0].message.content()), "改")
  match file.model {
    Some(model) => assert_eq(model.model_id, "demo-1")
    None => abort("model.init 丢了")
  }
  // 与完整回放做果比对：消息 / ref / 投影一致；prompt 只有完整回放有。
  let light = replay_for_transcript(file.text, "s")
  let full = replay_file(file.text, "s")
  assert_eq(light.messages, full.messages)
  assert_eq(light.refs, full.refs)
  assert_eq(light.projects.length(), full.projects.length())
  match (light.model, full.model) {
    (Some(a), Some(b)) => assert_eq(a.model_id, b.model_id)
    _ => abort("model 不一致")
  }
  match (light.prompt, full.prompt) {
    (None, Some(_)) => ()
    _ => abort("轻量回放不该解码 prompt.init；完整回放该有")
  }
  remove_file(path)
}
