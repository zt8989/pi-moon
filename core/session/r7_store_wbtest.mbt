// R7 评审收尾回归：容忍槽位对齐的历史版本豁免（R7-m2）。
//
// R7-m2：patch A1→A1' → resume（内存 = 投影视图，A1 槽是 A1'）→ 再 patch
// 同一条 A1→A1''（patch 只落文件，不动活会话内存）→ 触发压缩：内存里的
// 中间版本 A1' 既非投影前原文也非当前视图，旧 slot_same 判失配 → 整体转
// 兜底告警（unmerged=true），第二次投影失效。修后被 replace 过的真实槽位
// 再拿 acc.projects 里 targeting 同一 ref 的历史版本（文件里每次 replace
// 留一条 project 记录，即全部历史版本）比对，任一相等即放行，合并取最新版。

///|
/// Q1：resume 前后各 replace 一次（带未 flush 尾巴）→ 合并、不误告警、
/// 不静默丢，结果取文件里的最新版。
async test "R7-m2 Q1：同一条消息 resume 前后各 replace 一次 → 合并取最新版" {
  let path = session_test_path("r7-m2-q1")
  let _ = r6_two_turn_file(path, "s-r7m2q1")
  let a1 = r6_line_at(path, 1)
  // resume 前的第一次 replace：A1 → A1'（投影后的回答）。
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("投影后的回答", 5))).ok,
  )
  let resumed = match load_session(path, "s-r7m2q1") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  // 内存是 resume 时的视图：A1 槽持有中间版本 A1'。
  assert_true(r6_texts_of(resumed.messages).contains("投影后的回答"))
  // resume 后再 patch 同一条：A1 → A1''（二次投影的回答），只落文件。
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("二次投影的回答", 6))).ok,
  )
  // 未 flush 尾巴：本回合新的一问一答还在内存、没进文件。
  let kept : Array[@message.Message] = []
  for index in 0..<resumed.messages.length() {
    kept.push(resumed.messages[index])
  }
  kept.push(r6_user_msg("第三问", 30))
  kept.push(r6_asst_msg("第三答", 31))
  let outcome = projection_merge(path, r6_summary_plus(kept))
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  // A1 槽取文件里的最新版（A1''），尾巴原样保留。
  assert_eq(
    r6_texts_of(outcome.messages),
    "<summary>摘要</summary>,你好,二次投影的回答,第二问,第二答,第三问,第三答",
  )
  remove_file(path)
}

///|
/// 对照：内存里的版本不在该槽位的历史里（对不上投影历史）→ 照旧兜底告警、
/// 内存原样 —— 历史版本豁免没有放宽成无条件放行。
async test "R7-m2 对照：内存版本不在槽位历史里 → 照旧兜底告警" {
  let path = session_test_path("r7-m2-q1n")
  let _ = r6_two_turn_file(path, "s-r7m2q1n")
  let a1 = r6_line_at(path, 1)
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("投影后的回答", 5))).ok,
  )
  let resumed = match load_session(path, "s-r7m2q1n") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("二次投影的回答", 6))).ok,
  )
  // A1 槽换成与原文、当前视图、全部历史版本都无关的内容。
  let memory : Array[@message.Message] = []
  for index in 0..<resumed.messages.length() {
    if index == 1 {
      memory.push(r6_asst_msg("内存里的陌生版本", 9))
    } else {
      memory.push(resumed.messages[index])
    }
  }
  let outcome = projection_merge(path, r6_summary_plus(memory))
  assert_false(outcome.dropped)
  assert_true(outcome.unmerged)
  // 兜底：输出 = 内存原样，一条不丢。
  assert_eq(r6_texts_of(outcome.messages), r6_texts_of(r6_summary_plus(memory)))
  assert_true(r6_texts_of(outcome.messages).contains("内存里的陌生版本"))
  remove_file(path)
}
