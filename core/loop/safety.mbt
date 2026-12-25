// async safety 的机器可查不变量 —— 性质的**单一事实来源**。
//
// vHarness（arXiv 2612.20556）用 Verus 证明这些性质；pi-moon 没有证明工具链，
// 折中是：性质写成一个纯函数 `async_safety_violations(state)`，三类消费者共用
// 同一份定义：
//
//   1. 场景回归（async_safety_wbtest.mbt）—— 手工挑的竞态路径；
//   2. 有限深度穷举（model_check_wbtest.mbt）—— 从初始状态出发枚举全部
//      action 序列（带状态去重），断言每个可达状态都无违规；
//   3. 组合检验（runtime/composition_wbtest.mbt）—— 用注入的宿主 effect 表
//      跑整环，断言内核决定与宿主行为一致。
//
// 性质清单（编号与 docs/async-safety.md 一致）：
//   P1 结果配对：一个 toolCall 恰好一条同 id 结果，重复被忽略；
//   P4 协议合法：结果必须跟在调用后面，不存在无主结果；
//   P-Idle：回合收工后不留尾巴（开着的容器、待配对的调用、在跑的工具）；
//   P-Exec：executing 里的工具都在 pending_tool_calls 里（两份账一致）。

///|
/// 收集当前状态违反的 async safety 性质。空数组 = 全部成立。
///
/// 只读纯函数：不修改 state，不抛错。调用方（测试 / 穷举器）决定怎么处置。
pub fn async_safety_violations(state : @state.AgentState) -> Array[String] {
  let bad : Array[String] = []
  // messages 里的调用与结果：P1 / P4。
  let open : Array[String] = []
  let seen_results : Array[String] = []
  for message in state.messages {
    match message {
      @message.AssistantMsg(part) =>
        for block in part.content {
          match block {
            @message.ToolCallBlock(call) => open.push(call.id)
            _ => ()
          }
        }
      @message.ToolResultMsg(result) => {
        // P4：结果必须对应一个还没收尾的调用。
        let mut found = false
        let mut index = 0
        while index < open.length() {
          if open[index] == result.tool_call_id {
            found = true
            let _ = open.remove(index)
            break
          } else {
            index = index + 1
          }
        }
        if !found {
          bad.push("P4: toolResult 没有匹配的在先调用 id=" + result.tool_call_id)
        }
        // P1：同一 id 的结果至多一条。
        if seen_results.contains(result.tool_call_id) {
          bad.push("P1: toolResult 重复 id=" + result.tool_call_id)
        } else {
          seen_results.push(result.tool_call_id)
        }
      }
      _ => ()
    }
  }
  // P4（收尾面）：回合结束时消息里不能有没配对的调用 —— 否则下一轮请求
  // 就是「有调用无结果」的非法序列。
  if open.length() > 0 && state.phase == @common.Idle {
    bad.push(
      "P-Idle: idle 但消息里还有 " +
      open.length().to_string() +
      " 个未配对的调用",
    )
  }
  // P-Idle：回合收工后不留尾巴。
  if state.phase == @common.Idle {
    if state.pending_tool_calls.length() > 0 {
      bad.push(
        "P-Idle: idle 但还有 " +
        state.pending_tool_calls.length().to_string() +
        " 个待配对调用",
      )
    }
    if state.executing.length() > 0 {
      bad.push(
        "P-Idle: idle 但还有 " +
        state.executing.length().to_string() +
        " 个执行中的工具",
      )
    }
    // 回合容器**有意**留到下一跳：idle 先落，turn.end 由接线立刻补发
    // （followUp / steer 的投递决策住在 TurnEnd 里）。组合观测器会看到这一
    // 瞬态，不算违规；step / 工具节点 / 两份账目则是与 idle 原子关闭的。
    if state.open_step_node_id is Some(_) {
      bad.push("P-Idle: idle 但 step 容器还开着")
    }
    if state.open_tool_node_ids.size() > 0 {
      bad.push("P-Idle: idle 但还有开着的工具节点")
    }
  }
  // P-Exec：两份账一致。
  for tool in state.executing {
    let mut found = false
    for call in state.pending_tool_calls {
      if call.id == tool.call.id {
        found = true
        break
      }
    }
    if !found {
      bad.push("P-Exec: executing 里的工具不在 pending_tool_calls id=" + tool.call.id)
    }
  }
  bad
}

///|
/// 状态指纹：穷举器的去重键。取决定状态空间的字段的粗粒度摘要 ——
/// 相同指纹的状态在性质上等价（保守：指纹不同的状态可能其实等价，
/// 只影响去重效率，不影响正确性）。
pub fn state_fingerprint(state : @state.AgentState) -> String {
  let buf = StringBuilder()
  buf.write_string(state.phase.name())
  buf.write_string("|a=")
  buf.write_string(state.aborted.to_string())
  buf.write_string("|c=")
  buf.write_string(state.compacting.to_string())
  buf.write_string(state.compact_requested.to_string())
  buf.write_string("|m=")
  buf.write_string(state.messages.length().to_string())
  for message in state.messages {
    match message {
      @message.UserMsg(_) => buf.write_string("u")
      @message.AssistantMsg(part) => {
        buf.write_string("a")
        for block in part.content {
          match block {
            @message.ToolCallBlock(_) => buf.write_string("T")
            _ => buf.write_string(".")
          }
        }
      }
      @message.ToolResultMsg(result) => {
        buf.write_string("r")
        buf.write_string(result.is_error.to_string())
      }
      @message.SystemMsg(_) => buf.write_string("s")
    }
  }
  buf.write_string("|p=")
  buf.write_string(state.pending_tool_calls.length().to_string())
  buf.write_string("|e=")
  buf.write_string(state.executing.length().to_string())
  buf.write_string("|q=")
  buf.write_string(state.steer_queue.length().to_string())
  buf.write_string("/")
  buf.write_string(state.follow_up_queue.length().to_string())
  buf.write_string("|ot=")
  buf.write_string(match state.open_turn_node_id {
    Some(_) => "1"
    None => "0"
  })
  buf.write_string("|os=")
  buf.write_string(match state.open_step_node_id {
    Some(_) => "1"
    None => "0"
  })
  buf.write_string("|sr=")
  buf.write_string(match state.stop_reason {
    Some(reason) => reason.name()
    None => "-"
  })
  buf.to_string()
}
