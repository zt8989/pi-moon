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

///|
/// R7-m3：删除恒真「账目校验」后的行为锁 —— 对齐区间内含已删除条目 +
/// 未 flush 尾巴的 2.5 合并：输出条数必须是「summary + 区间存活条目 +
/// 尾巴」，被删消息不出现。这条形状正是旧校验声称要防护的形状，
/// 由 slot_same / poisoned 真实防护，条目数行为在这里锁住。
async test "R7-m3 对齐区间含删除条目 + 尾巴：条目数与内容精确" {
  let path = session_test_path("r7-m3-del")
  let _ = r6_two_turn_file(path, "s-r7m3del")
  // resume 前的老 delete：U2（落对齐区间内）。
  let u2 = r6_line_at(path, 2)
  assert_true(apply_patch(path, r6_patch(u2, "delete", "null")).ok)
  let resumed = match load_session(path, "s-r7m3del") {
    Some(loaded) => loaded
    None => abort("reload failed")
  }
  assert_eq(r6_texts_of(resumed.messages), "你好,你好呀,第二答")
  // resume 后的新 replace：A2 → 新投影的第二答（只落文件）。
  let a2 = r6_line_at(path, 3)
  assert_true(
    apply_patch(path, r6_patch(a2, "replace", r6_user_json("新投影的第二答", 30))).ok,
  )
  // 未 flush 尾巴：本回合新的一问一答。
  let kept : Array[@message.Message] = []
  for index in 0..<resumed.messages.length() {
    kept.push(resumed.messages[index])
  }
  kept.push(r6_user_msg("第三问", 30))
  kept.push(r6_asst_msg("第三答", 31))
  let outcome = projection_merge(path, r6_summary_plus(kept))
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  // summary 1 条 + 区间存活 3 条（U2 已删不出现）+ 尾巴 2 条 = 6 条。
  assert_eq(
    r6_texts_of(outcome.messages),
    "<summary>摘要</summary>,你好,你好呀,新投影的第二答,第三问,第三答",
  )
  assert_false(r6_texts_of(outcome.messages).contains("第二问"))
  remove_file(path)
}

///|
/// obs-2 降噪：纯 delete 落在被摘要吞掉的历史上不再置 dropped 提醒 ——
/// 被删消息本来就不会回来，没有「压缩后重新 patch」可言。
async test "obs-2 纯 delete 落摘要区：dropped=false，不再噪声提醒" {
  let path = session_test_path("r7-obs2-del")
  let _ = r6_two_turn_file(path, "s-r7obs2del")
  // delete A1（落摘要区），内存只留回合 2。
  let a1 = r6_line_at(path, 1)
  assert_true(apply_patch(path, r6_patch(a1, "delete", "null")).ok)
  let kept = [r6_user_msg("第二问", 20), r6_asst_msg("第二答", 21)]
  let outcome = projection_merge(path, r6_summary_plus(kept))
  assert_false(outcome.dropped)
  assert_false(outcome.unmerged)
  // 被删消息不出现在合并结果里。
  assert_eq(r6_texts_of(outcome.messages), "<summary>摘要</summary>,第二问,第二答")
  remove_file(path)
}

///|
/// obs-2 对照：replace 落在被摘要吞掉的历史上仍要提醒 —— 内容随摘要失效，
/// 「压缩后重新 patch」对 replace 才有意义。
async test "obs-2 对照：replace 落摘要区仍置 dropped 提醒" {
  let path = session_test_path("r7-obs2-rep")
  let _ = r6_two_turn_file(path, "s-r7obs2rep")
  let a1 = r6_line_at(path, 1)
  assert_true(
    apply_patch(path, r6_patch(a1, "replace", r6_asst_json("改写后的回答", 5))).ok,
  )
  let kept = [r6_user_msg("第二问", 20), r6_asst_msg("第二答", 21)]
  let outcome = projection_merge(path, r6_summary_plus(kept))
  assert_true(outcome.dropped)
  assert_false(outcome.unmerged)
  // 合并用文件里的新版（改写后的回答落在摘要区外不成立 —— 它就在摘要区，
  // 提醒的内容是「它随摘要失效了」）。
  assert_eq(r6_texts_of(outcome.messages), "<summary>摘要</summary>,第二问,第二答")
  remove_file(path)
}
