// R9 回归：R8-m3 收尾 persist 的窄窗口（R9-m1）。
//
// R9-m1：0b6d432 把 QueueClear 收尾放进了 tail loop 稳定判定**之后**，那一次
// web_persist_locked 的 flush 在文件 IO 上 yield，期间到达的排队输入落在
// 「已清队」与「reset 入队」之间 —— 修前既不在刚才那份 flush 里，又被
// ConversationReset 整体换掉，两个文件都没有。
// 修法：清队 + persist 纳入 tail loop 稳定判定（dirty_gen 未变、queued==0、
// !busy、两条队列全空才 break），break 到 enqueue(reset) 保持无 yield。
//
// 用例形状来自 R9 评审探针（真实 web_new_session + 真实 web_queue_input，
// 输入精确投在 switching==true 且两条队列已空的窗口里）。

///|
/// 换会话窗口扫描：基线排队 steer 确保走 QueueClear 分支；spam 把输入精确
/// 投进「QueueClear 已归约、reset 未归约」的窗口。每条输入必须至少落进
/// 旧/新一个文件 —— 两个文件都没有即蒸发。
async fn r9_window_run(dir : String, spam : Bool) -> Unit {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(1)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, old_paths) = r6_web_setup(dir, table, abort_ref)
  let stop = @ref.Ref(false)
  let done = @ref.Ref(false)
  let sent = @ref.Ref(0)
  let new_paths : @ref.Ref[@session.SessionPaths?] = @ref.Ref(None)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    // 流式回合开工，effect 阻塞中。
    agent.enqueue(
      @action.UserMessage({ text: "RACE-在跑回合", content: [], }),
    )
    @async.sleep(30)
    assert_true(agent.busy())
    // 基线排队输入：换会话时走 QueueClear 留痕分支。
    for i in 0..<300 {
      agent.reduce_inline(
        @action.QueueInput({
          text: "RACEBASE" + i.to_string() + " 基线排队输入",
          content: [],
          kind: @common.Steer,
        }),
      ) catch {
        _ => ()
      }
    }
    if spam {
      group.spawn_bg(async fn() {
        // 精确对准收尾窗口：switching 已置真、两条队列已清（QueueClear 已
        // 归约）、reset 还没归约 —— 修前这正是最后一次 persist 的 IO yield。
        while !done.val && sent.val < 200 {
          if shared.switching.val &&
            agent.state.steer_queue.is_empty() &&
            agent.state.follow_up_queue.is_empty() {
            web_queue_input(
              agent,
              "RACESPM" +
              sent.val.to_string() +
              " 收尾窗口期间到达的排队输入",
              Some(@common.Steer),
            )
            sent.val = sent.val + 1
          }
          @async.sleep(1)
        }
      })
    }
    new_paths.val = Some(web_new_session(shared, agent, dir, "/web/cwd"))
    done.val = true
    @async.sleep(300)
    stop.val = true
    @async.sleep(5)
    assert_true(saw_abort.val)
    let old_text = web_test_read(old_paths.file)
    let new_text = web_test_read(new_paths.val.unwrap().file)
    assert_eq(web_test_count_headers(old_text), 1)
    assert_eq(web_test_count_headers(new_text), 1)
    // 基线排队输入：全部留旧文件（清队未投递节点）。
    let mut base_missing = 0
    for i in 0..<300 {
      let marker = "RACEBASE" + i.to_string()
      if !(old_text.contains(marker) || new_text.contains(marker)) {
        base_missing = base_missing + 1
      }
    }
    assert_eq(base_missing, 0)
    if spam {
      // 窗口确实被打开过（探针命中过收尾 persist 的 IO yield）。
      assert_true(sent.val > 0)
      // 每条窗口输入至少落进旧/新一个文件；两边都有也不可能（回合不跨代次）。
      let mut missing = 0
      for i in 0..<sent.val {
        let marker = "RACESPM" + i.to_string()
        let in_old = old_text.contains(marker)
        let in_new = new_text.contains(marker)
        if !in_old && !in_new {
          missing = missing + 1
        }
        assert_false(in_old && in_new)
      }
      assert_eq(missing, 0)
    } else {
      // 对照：新文件只有 header，基线输入不泄漏进新会话。
      assert_false(new_text.contains("RACEBASE"))
    }
    let _ = release
  })
  @fs.rmdir(dir, recursive=true) catch {
    _ => ()
  }
}

///|
async test "R9-m1 对照：无窗口输入，基线排队输入全部留旧文件" {
  r9_window_run("_build/webui-test/r9-window-control", false)
}

///|
async test "R9-m1 收尾 persist 期间到达的输入不得蒸发（旧/新至少落一个）" {
  r9_window_run("_build/webui-test/r9-window-spam", true)
}
