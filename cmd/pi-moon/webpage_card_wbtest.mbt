// 工具卡片保留截断标记（P3 配套）—— 纯状态机测试：直接喂 ToolStart /
// ToolResult / ToolProgress，验帧序列。native-only（pagepage 桥是 native 独有）。

///|
/// 喂一条 action，拿回全部帧文本的拼接（断言用 contains 就够，不锁字节）。
fn card_frames_for(
  action : @action.AgentAction,
) -> Array[(String, String)] {
  let open : Map[String, Int] = Map([])
  let (_, frames) = pi_tool_event_frames(0, open, action)
  frames
}

///|
/// T21：截断的结果 —— 标记在文本中段，尾部摘录会裁掉它；卡片 delta 必须
/// 同时看得见标记（省略 + 完整输出路径）与尾部。
test "T21：截断结果的卡片 delta 含标记与尾部" {
  let head = "first line\nsecond line\n"
  let marker = "[... 21 lines omitted (101B), lines 4-24 of 30; full output (up to the moment the command exited; later background output may follow): /tmp/out.log; search: grep -n '<pattern>' /tmp/out.log; view: sed -n '4,24p' /tmp/out.log]"
  // 尾部超过卡片摘录上限（2000 字符），标记必然被尾部摘录裁掉。
  let tail_lines : Array[String] = []
  for i in 0..<300 {
    tail_lines.push("tail-line-" + i.to_string() + " padding padding padding padding padding padding padding")
  }
  let text = head + marker + "\n" + tail_lines.join("\n")
  let frames = card_frames_for(
    @action.ToolResult({
      tool_call_id: "call-1",
      tool_name: "bash",
      content: [@message.Text(text)],
      is_error: false,
      timestamp: 0L,
    }),
  )
  let mut delta = ""
  for frame in frames {
    let (kind, payload) = frame
    if kind == "content_block_delta" {
      delta = payload
    }
  }
  assert_true(delta.contains("content_block_delta"))
  assert_true(delta.contains("[... 21 lines omitted"))
  assert_true(delta.contains("/tmp/out.log"))
  assert_true(delta.contains("tail-line-299"))
}

///|
test "T21：短结果卡片逐字保留（不受摘录包装影响）" {
  let frames = card_frames_for(
    @action.ToolResult({
      tool_call_id: "call-2",
      tool_name: "bash",
      content: [@message.Text("plain output")],
      is_error: false,
      timestamp: 0L,
    }),
  )
  let mut delta = ""
  for frame in frames {
    let (kind, payload) = frame
    if kind == "content_block_delta" {
      delta = payload
    }
  }
  assert_true(delta.contains("plain output"))
  assert_false(delta.contains("…\\n"))
}

///|
test "T21：ToolProgress 的卡片帧不变（仍走尾部摘录，无标记补写）" {
  // 进度帧挂在已开的卡片上：先 ToolStart 再 ToolProgress。
  let open : Map[String, Int] = Map([])
  let start_frames = pi_tool_event_frames(
    0,
    open,
    @action.ToolStart({ id: "call-3", name: "bash", arguments: "{\"command\":\"x\"}" }),
  ).1
  let mut delta_start = ""
  let mut delta = ""
  for frame in start_frames {
    let (kind, payload) = frame
    if kind == "content_block_start" {
      delta_start = payload
    }
  }
  let progress_frames = pi_tool_event_frames(
    1,
    open,
    @action.ToolProgress({
      tool_call_id: "call-3",
      content: [@message.Text("partial snapshot")],
    }),
  ).1
  for frame in progress_frames {
    let (kind, payload) = frame
    if kind == "content_block_delta" {
      delta = payload
    }
  }
  assert_true(delta_start.contains("content_block_start"))
  assert_true(delta.contains("partial snapshot"))
  assert_false(delta.contains("full output"))
}
