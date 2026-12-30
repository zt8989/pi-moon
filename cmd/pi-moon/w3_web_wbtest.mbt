// W3 回归：空闲 0ms 双发 /api/send（默认 auto），第二条不得被静默丢弃。
//
// W3（范围外既有，来自 464e652）：两条请求都在泵归约第一条之前入队；
// Agent::run 先清外部队列再跑 deferred effect，第二条 UserMessage 归约时
// 相位已是 Thinking，transition_user_message 的相位守卫原样返回 ——
// messages / 轨迹 / 文件都没有它，SSE 却照发 user、HTTP 两条都回 ok。
// 修法（core/loop/transition.mbt）：回合在跑时到达的 user.message 与
// QueueInput 的在跑分支同形按 steer 排队，由 tool.batch.done / turn.end
// 续投 —— 第二条正常处理，不再是静默丢失。

///|
/// 真机双发的单测形状：空闲时连续两次 web_queue_input（/api/send handler
/// 的原样调用，auto → None），两条都赶在泵归约第一条之前入队；第一条开工、
/// 第二条排队；放行后第二回合投递；两条全文都落进会话文件。
async test "W3 空闲双发：第二条按 steer 排队续投，两条全文落盘" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(1)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, old_paths) = r6_web_setup("_build/webui-test/w3-double", table, abort_ref)
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    // 空闲 0ms 双发（泵还没来得及归约第一条）：web_queue_input 与
    // /api/send handler 逐字同形，auto 走 None 分支。
    web_queue_input(agent, "双发第一条", None)
    web_queue_input(agent, "双发第二条", None)
    assert_eq(agent.queued(), 2)
    // 泵归约：第一条开工；第二条修前被相位守卫静默丢弃（messages / 队列
    // 都没有它），修后在 steer_queue 里等回合内投递。
    @async.sleep(20)
    assert_true(agent.busy())
    assert_eq(agent.state.steer_queue.length(), 1)
    assert_eq(agent.state.steer_queue[0].text, "双发第二条")
    let mut first_only = 0
    for m in agent.state.messages {
      if @message.contents_text(m.content()) == "双发第一条" {
        first_only = first_only + 1
      }
    }
    assert_eq(first_only, 1)
    // 放行第一回合 → turn.end 投 steer → 第二回合跑完。
    release.val = true
    let mut ticks = 0
    while agent.state.turn_index < 2 && ticks < 1000 {
      @async.sleep(5)
      ticks = ticks + 1
    }
    assert_eq(agent.state.turn_index, 2)
    assert_true(agent.state.phase == @common.Idle)
    // 两条全文都进了对话（修前第二条蒸发）。
    let mut found = 0
    for m in agent.state.messages {
      if @message.contents_text(m.content()) == "双发第二条" {
        found = found + 1
      }
    }
    assert_eq(found, 1)
    // 落盘器（20ms tick）把两条全文写进会话文件。
    @async.sleep(80)
    stop.val = true
    @async.sleep(5)
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    assert_true(old_text.contains("双发第一条"))
    assert_true(old_text.contains("双发第二条"))
    let _ = saw_abort
  })
  @fs.rmdir("_build/webui-test/w3-double", recursive=true) catch { _ => () }
  let _ = abort_ref
  let _ = release
}
