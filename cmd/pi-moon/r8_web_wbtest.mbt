// R8 回归：回合中排队 steer → 换会话，排队输入不得凭空消失。
//
// R8-m3：O1 之后 TurnEnd 中断不再把排队 steer 投成被掐的回合（R7 时代它们
// 作为「steer: …」节点留在旧文件），ConversationReset 又整体换
// create_initial_state、队列不随迁 —— 不修的话这段用户输入从所有文件里
// 蒸发。修法：web_new_session 收尾 persist 之前 QueueClear 清队留痕（每条
// 落 Aborted 轨迹节点，全文进 detail），persist 把它写进旧文件。

///|
async test "R8-m3 回合中排队 steer 换会话：全文留旧文件（清队未投递），不进新会话" {
  let abort_ref = @ref.Ref(false)
  let release = @ref.Ref(false)
  let saw_abort = @ref.Ref(false)
  let blocks = @ref.Ref(1)
  let table = r6_web_blocking_table(abort_ref, release, saw_abort, blocks)
  let (agent, shared, old_paths) = r6_web_setup(
    "_build/webui-test/r8m3-steer",
    table,
    abort_ref,
  )
  let stop = @ref.Ref(false)
  @async.with_task_group(group => {
    r6_web_spawn_loops(group, agent, shared, stop)
    // 流式回合开工，effect 阻塞中。
    agent.enqueue(@action.UserMessage({ text: "在跑回合的问题", content: [] }))
    @async.sleep(30)
    assert_true(agent.busy())
    // 回合中排队 steer（/api/send 的 reduce_inline 分支）。
    web_queue_input(agent, "换会话前排队的话", Some(@common.Steer))
    assert_eq(agent.state.steer_queue.length(), 1)
    // 紧接点「新会话」：abort 门掐掉回合（O1：TurnEnd 中断不投 steer），
    // 收尾 QueueClear 落痕 + persist 进旧文件，reset 换新会话。
    let new_paths = web_new_session(
      shared,
      agent,
      "_build/webui-test/r8m3-steer",
      "/web/cwd",
    )
    assert_true(saw_abort.val)
    @async.sleep(40)
    stop.val = true
    @async.sleep(5)
    // 队列已清（旧 state 被 QueueClear 清掉，新 state 天生为空）。
    assert_eq(agent.state.steer_queue.length(), 0)
    assert_eq(agent.state.follow_up_queue.length(), 0)
    // 两条路都不该把 steer 的话投进对话（中断不投 / reset 换新）。
    let mut delivered = false
    for m in agent.state.messages {
      if @message.contents_text(m.content()) == "换会话前排队的话" {
        delivered = true
      }
    }
    assert_false(delivered)
    // 旧文件：steer 全文在（清队未投递节点）—— 修前这里 grep 不到，蒸发。
    let old_text = web_test_read(old_paths.file)
    assert_eq(web_test_count_headers(old_text), 1)
    assert_true(old_text.contains("换会话前排队的话"))
    assert_true(old_text.contains("未投递"))
    // 新文件：只有 header，无旧对话泄漏。
    let new_text = web_test_read(new_paths.file)
    assert_eq(web_test_count_headers(new_text), 1)
    assert_false(new_text.contains("换会话前排队的话"))
    let _ = shared
  })
  @fs.rmdir("_build/webui-test/r8m3-steer", recursive=true) catch { _ => () }
  let _ = release
}
