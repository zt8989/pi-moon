// 状态迁移表：action → 下一个状态（纯函数，不产生 Cmd）。
//
// 每个 action 一个 handler，写在同一个 `match` 里 —— 与接线表分开，
// 但两者由 `reduce()` 串起来：**接线读的是迁移之后的状态**。
// 原因：像 LlmFailed 判出的 `retrying` 正是它的迁移刚算出来的；传旧状态的话，
// 接线永远看不到本次 action 造成的新事实，重试就发不出去。

///|
fn[T] drop_first(items : Array[T]) -> Array[T] {
  let out : Array[T] = []
  for index in 1..<items.length() {
    out.push(items[index])
  }
  out
}

///|
fn queue_head(items : Array[@state.QueuedInput]) -> @state.QueuedInput? {
  if items.is_empty() {
    None
  } else {
    Some(items[0])
  }
}

///|
fn max_turns_reached(state : @state.AgentState) -> Bool {
  match state.max_turns {
    Some(limit) => state.turns >= limit
    None => false
  }
}

///|
fn int_max(a : Int32, b : Int32) -> Int32 {
  if a > b {
    a
  } else {
    b
  }
}

///|
/// 用户真正说出了一句话：补装载节点、补模型变更、开 user 节点、归零计数器。
///
/// 被 `UserMessage` 与 `QueueInput`（空闲时）共用 —— 写两遍必然漂移，
/// 而漂移的后果是「第二个回合的计数从 1 开始」。
fn transition_user_message(
  state : @state.AgentState,
  input : @action.UserInput,
  now : Int64,
) -> @state.AgentState {
  if state.phase != @common.Idle {
    return state
  }
  // 压缩中不接受新话：压缩会整份换掉 messages，那句新话要是先进去了，
  // 摘要回来时会连同它一起被换掉。
  if state.compacting {
    return state
  }
  let content = if input.content.is_empty() {
    [@message.Text(input.text)]
  } else {
    input.content
  }
  let message : @message.Message = @message.UserMsg({
    content,
    timestamp: now,
    compaction_summary: false,
    tokens_before: 0,
  })
  // 顺序就是它们在树上的顺序：装载节点 → 换过模型那一笔 → user 节点。
  let begun = begin_trace(state, now)
  let with_model = flush_model_change({ ..state, trace: begun, }, now)
  let (tree, _node) = @trace.append_node(
    with_model.trace,
    with_model.trace.tip_id,
    @trace.User,
    @trace.Ok,
    @common.summarize(input.text),
    now,
    detail=input.text,
    message~,
    ended_at=now,
  )
  let counters = new_turn_counters()
  {
    ..with_model,
    trace: tree,
    trace_begun: true,
    phase: @common.Thinking,
    error: None,
    error_node_id: None,
    error_kind: None,
    stop_reason: None,
    stop_cause: None,
    stop_cause_detail: None,
    aborted: false,
    turns: counters.turns,
    llm_attempts: counters.llm_attempts,
    retrying: counters.retrying,
    step_index: counters.step_index,
    turn_steps: counters.turn_steps,
    streaming_text: "",
    thinking_text: "",
    pending_tool_calls: [],
    executing: [],
    messages: state.messages.add([message]),
    open_llm_node_id: None,
    open_step_node_id: None,
    // **不填 open_turn_node_id**：回合容器由 TurnStart 开（它才是「回合开始」
    // 这件事）。这里抢先填上会让 TurnStart 的防重入守卫直接返回，
    // 于是树上永远没有 turn 节点。
    open_turn_node_id: None,
  }
}

///|
/// UI 事件的迁移：换掉 `state.ui`，其余字段原样共用。
///
/// 滚动语义是「离底部的行数」：0 = 跟随底部，上界由渲染层按内容高度夹
/// （与旧实现一致），所以「到顶」直接写一个大数。选中项的越界夹回在
/// `picker_moved`：先比较后相加，极大 / 极小的 delta 不会在 Int32 上溢出。
fn transition_ui(
  state : @state.AgentState,
  event : @action.UiAction,
) -> @state.AgentState {
  let ui = state.ui
  let next : @state.UiState = match event {
    @action.PageToggled =>
      {
        ..ui,
        page: if ui.page == @action.UiChat {
          @action.UiTrace
        } else {
          @action.UiChat
        },
      }
    @action.ExpandToggled => { ..ui, expanded: !ui.expanded, }
    @action.Scrolled(pane, delta) =>
      match pane {
        @action.UiChat =>
          { ..ui, chat_scroll: int_max(ui.chat_scroll + delta, 0), }
        @action.UiTrace =>
          { ..ui, trace_scroll: int_max(ui.trace_scroll + delta, 0), }
      }
    @action.ScrollHome(pane) =>
      match pane {
        @action.UiChat => { ..ui, chat_scroll: 1000000, }
        @action.UiTrace => { ..ui, trace_scroll: 1000000, }
      }
    @action.ScrollEnd(pane) =>
      match pane {
        @action.UiChat => { ..ui, chat_scroll: 0, }
        @action.UiTrace => { ..ui, trace_scroll: 0, }
      }
    @action.PickerOpened(data) =>
      {
        ..ui,
        picker: Some({
          kind: data.kind,
          title: data.title,
          items: data.items.copy(),
          selected: data.selected,
        }),
      }
    @action.PickerClosed => { ..ui, picker: None, }
    @action.PickerMoved(delta) =>
      match ui.picker {
        Some(picker) => { ..ui, picker: Some(picker_moved(picker, delta)), }
        None => ui
      }
  }
  { ..state, ui: next, }
}

///|
fn picker_moved(picker : @state.UiPicker, delta : Int32) -> @state.UiPicker {
  let last = int_max(picker.items.length() - 1, 0)
  let selected = if delta >= 0 {
    if delta >= last - picker.selected {
      last
    } else {
      picker.selected + delta
    }
  } else if delta < -picker.selected {
    0
  } else {
    picker.selected + delta
  }
  { ..picker, selected, }
}

///|
pub fn transition(
  state : @state.AgentState,
  action : @action.AgentAction,
  now : Int64,
) -> @state.AgentState {
  match action {
    // ── 装载 ──
    @action.PromptInit(data) => {
      let prompt : @state.PromptState = {
        system_prompt: data.system_prompt,
        tools: data.tools,
        // 装载时那一批**单独留一份**：prompt head 的 toolsAdded 用它，
        // 之后工具集再变也不动。
        head_tools: Some(data.tools),
        declared_tools: data.tools,
        seeded: true,
      }
      let tool_names : Array[String] = []
      for tool in data.tools {
        tool_names.push(tool.name)
      }
      {
        ..state,
        // **已经开过树**的话（热重载），立刻追加新节点 —— 旧节点不改写。
        // 开局那次不走这里：树还没开，由第一条 user.message 统一补。
        trace: if state.trace_begun {
          append_prompt_nodes(state.trace, prompt, now)
        } else {
          state.trace
        },
        prompt,
        system_prompt: prompt.system_prompt,
        tool_names,
      }
    }
    @action.ModelInit(spec) => apply_model_spec(state, spec)
    @action.ModelChanged(spec) => {
      let next = apply_model_spec(state, spec)
      {
        ..next,
        // 树开着才置标记；关着的话 begin_trace 会从 state 读出那一刻生效的那一版。
        model_trace_dirty: if state.trace_begun {
          true
        } else {
          state.model_trace_dirty
        },
      }
    }
    @action.ThinkingChanged(level) => {
      let model : @state.ModelState = { ..state.model, thinking_level: level, }
      {
        ..state,
        model,
        thinking_level: level,
        model_trace_dirty: if state.trace_begun {
          true
        } else {
          state.model_trace_dirty
        },
      }
    }
    // ── 用户输入 ──
    @action.UserMessage(input) =>
      // W3：回合在跑时到达的用户话不再被相位守卫静默丢弃 —— 与 QueueInput
      // 的在跑分支同形按 steer 排队，由 tool.batch.done / turn.end 续投。
      // 真机形状：空闲 0ms 双发 /api/send，两条都在泵归约第一条之前入队，
      // 第二条归约时相位已是 Thinking —— 修前原样返回，messages / 轨迹 /
      // 文件都没有它，SSE 却照发 user、HTTP 照回 ok。压缩中的拒收留在
      // transition_user_message 里不动（压缩会整份换掉 messages）。
      if state.phase != @common.Idle && !state.compacting {
        let item : @state.QueuedInput = {
          text: input.text,
          content: input.content,
          at: now,
        }
        { ..state, steer_queue: state.steer_queue.add([item]), }
      } else {
        transition_user_message(state, input, now)
      }
    @action.QueueInput(input) =>
      // 空闲时收到队列消息 = 用户在等一个回合，直接变成正常输入：
      // 那不是「打断」，是「接着说」。相位 idle 时既不会有 tool.batch.done
      // 也不会有 llm.done 来触发投递。
      if state.phase == @common.Idle {
        transition_user_message(
          state,
          { text: input.text, content: input.content, },
          now,
        )
      } else {
        let item : @state.QueuedInput = {
          text: input.text,
          content: input.content,
          at: now,
        }
        match input.kind {
          @common.Steer =>
            { ..state, steer_queue: state.steer_queue.add([item]), }
          @common.FollowUp =>
            { ..state, follow_up_queue: state.follow_up_queue.add([item]), }
        }
      }
    @action.QueueDelivered(input) => {
      // 防重入：一条已经在途时不接新的一条。
      // 否则连按两次「取队列」会把同一条消息发两遍。
      if state.delivering_input is Some(_) {
        return state
      }
      let is_steer = input.kind == @common.Steer
      let content = if input.content.is_empty() {
        [@message.Text(input.text)]
      } else {
        input.content
      }
      let message : @message.Message = @message.UserMsg({
        content,
        timestamp: now,
        compaction_summary: false,
        tokens_before: 0,
      })
      let with_model = flush_model_change(state, now)
      // steer 的 user 节点挂在**当前回合容器**下面（它是这回合里的一个额外输入）；
      // followUp 的则是**新回合的起点**，所以要挂在 tip 下面。
      let parent_id = if is_steer {
        match state.open_turn_node_id {
          Some(id) => Some(id)
          None => with_model.trace.tip_id
        }
      } else {
        with_model.trace.tip_id
      }
      let queued_label = if is_steer { "steer: " } else { "followUp: " }
      let (tree, _node) = @trace.append_node(
        with_model.trace,
        parent_id,
        @trace.User,
        @trace.Ok,
        queued_label + @common.summarize(input.text),
        now,
        detail=input.text,
        message~,
        meta=[("queued", input.kind.name())],
        ended_at=now,
      )
      let base : @state.AgentState = {
        ..with_model,
        trace: tree,
        messages: state.messages.add([message]),
        delivering_input: None,
        delivering_as: None,
        steer_queue: if is_steer {
          drop_first(state.steer_queue)
        } else {
          state.steer_queue
        },
        follow_up_queue: if is_steer {
          state.follow_up_queue
        } else {
          drop_first(state.follow_up_queue)
        },
      }
      if is_steer {
        // steer 不碰回合容器：它属于**当前**回合。但相位要离开 idle ——
        // 「接着往下走」这件事本身说明还有活要干。
        { ..base, phase: @common.Thinking, }
      } else {
        // **followUp 开新回合 —— 所以必须先把旧容器收尾。**
        // 不先关旧容器的话，新容器一开就会撞上 StepStart 的防重入守卫，
        // 而且树上会看到一个永远不闭合的回合。
        let closed = close_turn_node(
          base,
          now,
          @common.TurnCompleted,
          @common.turn_reason_text(@common.TurnCompleted),
        )
        let (opened_tree, opened_node) = @trace.append_node(
          closed.trace,
          closed.trace.tip_id,
          @trace.TurnStart,
          @trace.Pending,
          "回合 " + (closed.turn_index + 1).to_string(),
          now,
        )
        let counters = new_turn_counters()
        {
          ..closed,
          trace: opened_tree,
          open_turn_node_id: Some(opened_node.id),
          open_turn_seq: Some(closed.turn_index + 1),
          turn_index: closed.turn_index + 1,
          turns: counters.turns,
          llm_attempts: counters.llm_attempts,
          retrying: counters.retrying,
          step_index: counters.step_index,
          turn_steps: counters.turn_steps,
        }
      }
    }
    @action.QueueClear =>
      if state.steer_queue.is_empty() && state.follow_up_queue.is_empty() {
        state
      } else {
        // 清队 = 这些输入永远不再投递，但**不许凭空消失**（R8-m3）：每条排队
        // 输入落一个轨迹节点，全文进 detail。O1 之后 TurnEnd 中断不再把排队
        // steer 投成被捾的回合，Web UI 换会话若不记这一笔，用户排进来的话会
        // 从所有文件里蒸发（R7 同形状下它们是旧文件里的「steer: …」节点）。
        // 不进 messages：它从没发给模型，resume 时不能凭空出现在上下文里。
        // 父节点取 tip（此刻回合已收尾）；状态 Aborted：排队过、没跑过。
        let mut tree = state.trace
        for (label, queue) in [
          ("steer", state.steer_queue),
          ("followUp", state.follow_up_queue),
        ] {
          for item in queue {
            let (next, _) = @trace.append_node(
              tree,
              tree.tip_id,
              @trace.User,
              @trace.Aborted,
              label + "（清队未投递）： " + @common.summarize(item.text),
              now,
              detail=item.text,
              meta=[("queued", label), ("undelivered", "true")],
              ended_at=now,
            )
            tree = next
          }
        }
        { ..state, trace: tree, steer_queue: [], follow_up_queue: [], }
      }
    // ── 回合 / 步 ──
    @action.TurnStart => {
      // 回合已经在跑就别再开一个。
      if state.open_turn_node_id is Some(_) {
        return state
      }
      // 空闲时来的 turn.start 是过期消息：回合流程里（user.message /
      // queue.delivered / turn.continue）相位都会先推到 thinking。
      // 乱开回合容器会让 idle 状态留尾巴。
      if state.phase == @common.Idle {
        return state
      }
      let turn_index = state.turn_index + 1
      // 「换过模型 / 档位」那一笔要在容器**之前**落下 ——
      // 树上的 model.init 说的是「这一轮用的是这个」，所以必须在 turn.start 上面。
      let with_model = flush_model_change(state, now)
      let (tree, node) = @trace.append_node(
        with_model.trace,
        with_model.trace.tip_id,
        @trace.TurnStart,
        @trace.Pending,
        "回合 " + turn_index.to_string(),
        now,
      )
      {
        ..with_model,
        trace: tree,
        open_turn_node_id: Some(node.id),
        turn_index,
        // 新回合从头数 step（而 turn_index 是会话级的，不归零）。
        step_index: 0,
        turn_steps: 0,
      }
    }
    @action.TurnEnd => {
      if state.open_turn_node_id is None {
        return state
      }
      // 结局由 state 推：stop_reason 说出「哪一类停下」，stop_cause 说得更准。
      let reason = match state.stop_cause {
        Some(@common.CauseMaxTurns) => @common.TurnMaxTurns
        Some(@common.CauseCompleted) => @common.TurnCompleted
        _ =>
          match state.stop_reason {
            Some(@common.Completed) => @common.TurnCompleted
            Some(@common.StopReason::Aborted) => @common.TurnAborted
            _ =>
              if state.aborted {
                @common.TurnAborted
              } else {
                @common.TurnError
              }
          }
      }
      let closed = close_turn_node(
        state,
        now,
        reason,
        @common.turn_reason_text(reason),
      )
      // **关回合后 followUp 直接开新回合 —— 在这条迁移里做，不是接线里。**
      // 这条路是被 llm.done / llm.failed / tool.batch.done 触发的，
      // 从那几个 effect 回来的时刻，从这里 redispatch 出去的 action 没人冲刷。
      // followUp 优先；**没有 followUp 时也要投递 steer**：steer 的正常时机是
      // `tool.batch.done`，但模型可能直接说完（没有工具批次），那条话就永远卡在
      // 队列里。对用户来说它是「生成中说的下一句」，与 followUp 同一个落点。
      //
      // 但**中断时不投**：用户按了 Esc，说「这一回合到此为止」——自动把队列里
      // 的话变成新回合等于取消被撤销。队列原封不动地留着：闲时 Esc 会把话
      // 还回输入框，`/continue` 能重新开跑。这是 async safety 的「撤销完整性」：
      // 取消不仅要停当前动作，也不能放出本来排在这个动作后面的动作。
      if state.aborted {
        return { ..closed, step_index: 0, turn_steps: state.turn_steps, }
      }
      let kind = match queue_head(state.follow_up_queue) {
        Some(_) => @common.FollowUp
        None => @common.Steer
      }
      let next = match queue_head(state.follow_up_queue) {
        Some(queued) => Some(queued)
        None => queue_head(state.steer_queue)
      }
      match next {
        None => { ..closed, step_index: 0, turn_steps: state.turn_steps, }
        Some(queued) => {
          let flushed = flush_model_change(closed, now)
          // 新回合可能开着上一回合的半截调用（僵尸收口：迟到的重复 llm.done
          // 被相位守卫拒收，接线仍发 turn.end；工具批次也可能被打断）。与
          // transition_user_message 同口径补「工具没返回结果」，否则下一轮
          // 请求就是非法消息序列（W3 之后空闲双发的第二条也走这条投递）。
          let repaired = match repair_tail_tool_calls(closed.messages, now) {
            Some(messages) => messages
            None => closed.messages
          }
          let content = if queued.content.is_empty() {
            [@message.Text(queued.text)]
          } else {
            queued.content
          }
          let message : @message.Message = @message.UserMsg({
            content,
            timestamp: now,
            compaction_summary: false,
            tokens_before: 0,
          })
          let label = if kind == @common.Steer {
            "steer: "
          } else {
            "followUp: "
          }
          // 先把那句话作为 user 消息插进去（它开启新回合），再开回合容器 ——
          // 于是 user 节点在树上排在 turn.start 之前。
          let (user_tree, _user_node) = @trace.append_node(
            flushed.trace,
            flushed.trace.tip_id,
            @trace.User,
            @trace.Ok,
            label + @common.summarize(queued.text),
            now,
            detail=queued.text,
            message~,
            meta=[("queued", kind.name())],
            ended_at=now,
          )
          let (opened_tree, opened_node) = @trace.append_node(
            user_tree,
            user_tree.tip_id,
            @trace.TurnStart,
            @trace.Pending,
            "回合 " + (closed.turn_index + 1).to_string(),
            now,
          )
          let counters = new_turn_counters()
          {
            ..flushed,
            trace: opened_tree,
            open_turn_node_id: Some(opened_node.id),
            open_turn_seq: Some(closed.turn_index + 1),
            turn_index: closed.turn_index + 1,
            turns: counters.turns,
            llm_attempts: counters.llm_attempts,
            retrying: counters.retrying,
            step_index: counters.step_index,
            turn_steps: counters.turn_steps,
            messages: repaired.add([message]),
            follow_up_queue: if kind == @common.FollowUp {
              drop_first(closed.follow_up_queue)
            } else {
              closed.follow_up_queue
            },
            steer_queue: if kind == @common.Steer {
              drop_first(closed.steer_queue)
            } else {
              closed.steer_queue
            },
            // 新的一句话 = 上一回合的收工理由作废。
            stop_reason: None,
            stop_cause: None,
            stop_cause_detail: None,
            // 相位得离开 idle，否则 waitForIdle 会以为已经收工而提前返回。
            phase: @common.Thinking,
          }
        }
      }
    }
    @action.TurnContinue => {
      // 三条守卫：跑着不续（会开第二条并行的环）、压缩中不续、一条消息都没有不续。
      if state.phase != @common.Idle {
        return state
      }
      if state.compacting {
        return state
      }
      if state.messages.is_empty() {
        return state
      }
      let begun = begin_trace(state, now)
      let with_model = flush_model_change({ ..state, trace: begun, }, now)
      // 停在工具调用中途（进程被砍的典型现场）：补一条「工具没返回结果」，
      // 否则下一个请求就是非法消息序列。
      let repaired = match repair_tail_tool_calls(with_model.messages, now) {
        Some(messages) => messages
        None => with_model.messages
      }
      let counters = new_turn_counters()
      {
        ..with_model,
        trace_begun: true,
        phase: @common.Thinking,
        messages: repaired,
        error: None,
        error_node_id: None,
        error_kind: None,
        stop_reason: None,
        stop_cause: None,
        stop_cause_detail: None,
        aborted: false,
        turns: counters.turns,
        llm_attempts: counters.llm_attempts,
        retrying: counters.retrying,
        step_index: counters.step_index,
        turn_steps: counters.turn_steps,
        streaming_text: "",
        thinking_text: "",
        pending_tool_calls: [],
        executing: [],
        open_llm_node_id: None,
        open_step_node_id: None,
        open_turn_node_id: None,
      }
    }
    @action.StepStart => {
      // 防重入：上一个 step 还开着时不要又开一个。
      // 重试不走这里（容器一直开着，接线只补 agent.run）。
      if state.open_step_node_id is Some(_) {
        return state
      }
      // 空闲时来的 step.start 是过期消息（接线只会在回合流程里发它）——
      // 开一个没有回合的孤儿容器会打破「idle 不留尾巴」。
      if state.phase == @common.Idle && state.open_turn_node_id is None {
        return state
      }
      let mut base = state
      // **先把上一个回合收尾（幂等）。**
      //
      // 「开了新回合但上一个还没关」是一种真实存在的中间态 —— followUp 到达时
      // reducer 直接开新容器，而给旧回合发 turn.end 在那条路上发不出去。
      // 把收尾挂在「新回合之后下一步一定是 step.start」这条必然到来的边上。
      let stale_turn = match state.open_turn_node_id {
        Some(_) =>
          match state.open_turn_seq {
            Some(seq) => seq < state.turn_index
            None => false
          }
        None => false
      }
      if stale_turn {
        base = close_turn_node(
          base,
          now,
          @common.TurnCompleted,
          @common.turn_reason_text(@common.TurnCompleted),
        )
      }
      let (opened, _node) = open_step_node(base, now)
      // 新的一步从干净状态开始（上一条失败的红字不该带进新容器）。
      {
        ..opened,
        error: None,
        error_node_id: None,
        error_kind: None,
        aborted: false,
      }
    }
    @action.StepEnd(data) => {
      let closed = close_step_node(state, now, data.status)
      { ..closed, turn_steps: state.turn_steps, }
    }
    @action.AbortRequest => {
      // 只记标志：真的掐断（网络流 / 杀进程）由 effect 侧的 should_abort 闭包做，
      // 那边轮询到的是同一个事实。内核在这里只负责「知道」——之后
      // tool.batch.done 会看到 aborted 并直接收回合，不再起下一步。
      // 不清 executing / pending_tool_calls：每个 toolCall 必须有一条结果
      // （消息序列合法性），它们的收尾在 tool.result / 批次收尾路径上完成。
      { ..state, aborted: true, }
    }
    @action.AgentRun(_text) => {
      // 请求即将发起 —— 工具集的变化要**在这一刻**声明出去（只追加消息）。
      //
      // 这一步必须在防重入守卫**之前**：真实流程里 `StepStart` 刚把 step 容器
      // 打开，`open_step_node_id` 是 Some，守卫会把下面的状态重置整个跳过 ——
      // 而工具声明不能跳（否则 tools.changed 永远到不了模型）。
      let (messages, declared_tools) = with_tool_declarations(state, now)
      let with_declarations = {
        ..state,
        messages,
        prompt: { ..state.prompt, declared_tools, },
      }
      // 防重入：上一次 step 还开着时不要再重开（声明已经补上）。
      if state.phase == @common.Thinking && state.open_step_node_id is Some(_) {
        return with_declarations
      }
      // **相位守卫**：agent.run 只属于 thinking 相位。工具批次进行中
      // （calling-tools）穿进来的 agent.run 会把相位重置、清掉在跑的批次账目
      // —— 孤儿调用就是这么来的。接线对被忽略的 action 也会发命令，所以
      // 内核必须自己拒收，不能依赖发送方的自觉。
      if state.phase != @common.Thinking {
        return with_declarations
      }
      {
        ..with_declarations,
        phase: @common.Thinking,
        error: None,
        error_node_id: None,
        error_kind: None,
        aborted: false,
        streaming_text: "",
        thinking_text: "",
        pending_tool_calls: [],
        executing: [],
      }
    }
    // ── 流式 ──
    @action.LlmStarted => {
      if state.phase != @common.Thinking {
        return state
      }
      {
        ..state,
        stream_seq: state.stream_seq + 1,
        streaming_text: "",
        thinking_text: "",
      }
    }
    @action.LlmDelta(delta) => {
      if state.phase != @common.Thinking {
        return state
      }
      { ..state, streaming_text: state.streaming_text + delta, }
    }
    @action.LlmThinking(delta) => {
      if state.phase != @common.Thinking {
        return state
      }
      { ..state, thinking_text: state.thinking_text + delta, }
    }
    @action.LlmDone(data) => {
      // 只在 thinking 相位接受模型回复。CallingTools 期间又到的 llm.done 是
      // 过期消息（abort 后迟到的响应、重放的旧响应）：此时接手工具调用或
      // 收回合都会把正在进行的批次账目搅乱，还会留下无结果的调用。
      if state.phase != @common.Thinking {
        return state
      }
      let (part, tool_calls) = dedupe_tool_call_ids(state, data.message)
      let text = @message.contents_text(part.content)
      let message : @message.Message = @message.AssistantMsg(part)
      // 成功：在当前 step 下面挂 llm.result，由它推进 tip。
      // **这一步不开 step.end**：有工具时 step 还没完（工具批次也算在这个 step 里）。
      let closed = close_llm_success(state, now, text, message)
      let has_tools = !tool_calls.is_empty()
      // **用户按了停止**（pi-ai 把那份部分消息以 stop_reason = 'aborted' 交回来）。
      // 超时不算这一支：超时要在 effect 侧就拦住、报成可重试错误。
      let aborted = part.stop_reason == "aborted"
      // 中止时**不接手那些工具调用**：用户都喊停了，再跑 `rm -rf` 就很离谱。
      let continues = has_tools && !aborted
      // 无工具 = 模型自己说完了 —— 这是整个回合的终点，所以现在就把 step 关掉。
      let with_step = if continues {
        closed
      } else {
        close_step_node(
          closed,
          now,
          if aborted {
            @trace.Aborted
          } else {
            @trace.Ok
          },
        )
      }
      let usage = match part.usage { // 末步：缺省保留上一次
        Some(usage) => Some(usage)
        None => with_step.usage
      }
      let session_usage = match part.usage { // 累计：有账就加（aborted 也算，token 已计费）
        Some(usage) => @message.add_usage(with_step.session_usage, usage)
        None => with_step.session_usage
      }
      let error = if aborted {
        None
      } else {
        match part.error_message {
          Some(message) => Some(message)
          None => with_step.error
        }
      }
      let stop_reason = if continues {
        None
      } else if aborted {
        Some(@common.StopReason::Aborted)
      } else {
        Some(@common.Completed)
      }
      let stop_cause = if continues {
        None
      } else if aborted {
        Some(@common.CauseUser)
      } else {
        Some(@common.CauseCompleted)
      }
      let stop_detail = match stop_cause {
        Some(cause) => Some(@common.stop_cause_text(cause))
        None => None
      }
      {
        ..with_step,
        messages: with_step.messages.add([message]),
        streaming_text: "",
        thinking_text: "",
        turns: with_step.turns + 1,
        usage,
        session_usage,
        pending_tool_calls: if aborted {
          []
        } else {
          tool_calls
        },
        error,
        phase: if continues {
          @common.CallingTools
        } else {
          @common.Idle
        },
        stop_reason,
        stop_cause,
        stop_cause_detail: stop_detail,
        // 中止要记进 state（obs-1）：provider 轮询 should_abort 后以
        // stop_reason=aborted 交回半截消息时，AbortRequest 可能还排在
        // 队列里（泵卡在在跑的 effect 上）没归约 —— 不在这里置真的话，
        // turn.end 会照常把排队的 steer/followUp 投成新回合，与「中断
        // 时不投」相悖（首字前中止走 llm.failed(Aborted) 则没有这个洞）。
        aborted: state.aborted || aborted,
      }
    }
    @action.LlmFailed(data) => {
      let kind = data.kind
      let cause = @common.cause_from_kind(kind, data.cause)
      // **内核侧撤销**：失败落在工具批次中间时（宿主没来得及补结果——
      // 没有 should_abort 钩子的 effect 表、远程宿主、或单纯时序），内核
      // 自己为每个孤儿调用合成一条失败结果。消息序列的合法性（每个
      // toolCall 必须有结果）由内核保证，不依赖 effect 侧的自觉。
      let resolved_messages = resolve_orphan_tool_calls(state, now)
      let with_resolved = { ..state, messages: resolved_messages }
      // 只有一个确实在跑的 step 才谈得上「重试」；工具批次的失败走这里时
      // open_step_node_id 已是 None。
      let was_llm_attempt = state.open_step_node_id is Some(_)
      let can_retry = was_llm_attempt &&
        @common.is_retryable(kind) &&
        state.llm_attempts < state.max_llm_attempts
      let closed = close_llm_failure(
        with_resolved,
        now,
        data.error,
        kind,
        data.node_id,
        cause,
        can_retry,
      )
      if can_retry {
        // **重试不开新容器**：error 已经作为孩子挂进当前 step 容器，容器保持开着。
        // 尝试计数在这里 +1 —— 下一次失败时判据才能数对。
        {
          ..closed,
          llm_attempts: closed.llm_attempts + 1,
          phase: @common.Thinking,
          error: None,
          error_node_id: None,
          error_kind: None,
          retrying: true,
          streaming_text: "",
          thinking_text: "",
          executing: [],
          pending_tool_calls: [],
          aborted: false,
          // 还要重试 = 这一轮**没停**，别让界面以为收工了。
          stop_reason: None,
          stop_cause: None,
          stop_cause_detail: None,
        }
      } else {
        // 不重试（重试用尽 / 不可重试 / 工具批次失败）= 这一步真的结束，关掉容器。
        let with_step = close_step_node(
          closed,
          now,
          if kind == @common.LlmErrorKind::Aborted {
            @trace.Aborted
          } else {
            @trace.Errored
          },
        )
        {
          ..with_step,
          phase: @common.Idle,
          error: Some(data.error),
          error_kind: Some(kind),
          error_node_id: closed.error_node_id,
          retrying: false,
          streaming_text: "",
          thinking_text: "",
          executing: [],
          pending_tool_calls: [],
          aborted: kind == @common.LlmErrorKind::Aborted,
          stop_reason: if kind == @common.LlmErrorKind::Aborted {
            Some(@common.StopReason::Aborted)
          } else {
            Some(@common.Errored)
          },
          stop_cause: Some(cause),
          stop_cause_detail: Some(@common.stop_cause_text(cause)),
        }
      }
    }
    @action.LlmGiveup(data) => {
      let cause = @common.cause_from_kind(data.kind, data.cause)
      // 与 LlmFailed 同一纪律：批次中间的重试耗尽也要先回收孤儿调用。
      let resolved_messages = resolve_orphan_tool_calls(state, now)
      let state = { ..state, messages: resolved_messages }
      // stop 节点挂在 **turn 容器**下面（与 step 同理：回合是它们共同的父）。
      let parent_id = match state.open_turn_node_id {
        Some(id) => Some(id)
        None => state.trace.tip_id
      }
      let (tree, _node) = @trace.append_node(
        state.trace,
        parent_id,
        @trace.StopNode,
        @trace.Ok,
        data.error,
        now,
        detail=data.error,
        // 跟错误节点一样把 cause 记进 meta：树上就能看出「用户主动停了」
        // 而不是「模型坏了」。
        meta=[("kind", data.kind.name()), ("cause", cause.name())],
        ended_at=now,
      )
      // 重试已经用尽 = 这一步真的结束了，把 step 容器也关上。
      let with_step = close_step_node(
        { ..state, trace: tree, },
        now,
        if data.kind == @common.LlmErrorKind::Aborted {
          @trace.Aborted
        } else {
          @trace.Errored
        },
      )
      {
        ..with_step,
        phase: @common.Idle,
        error: Some(data.error),
        error_kind: Some(data.kind),
        retrying: false,
        streaming_text: "",
        thinking_text: "",
        executing: [],
          pending_tool_calls: [],
        stop_reason: if data.kind == @common.LlmErrorKind::Aborted {
          Some(@common.StopReason::Aborted)
        } else {
          Some(@common.Errored)
        },
        stop_cause: Some(cause),
        stop_cause_detail: Some(@common.stop_cause_text(cause)),
      }
    }
    // ── 工具 ──
    @action.ToolCall(calls) => {
      // llm.done 的迁移已经把相位推到 calling-tools 了，所以这里**不能**再要求 idle。
      // 空闲时来的 tool.call 是过期消息，忽略。
      if state.phase == @common.Idle {
        return state
      }
      { ..state, phase: @common.CallingTools, pending_tool_calls: calls, }
    }
    @action.ToolStart(call) => {
      // **无主工具调用拒收**：id 不在当前批次里（宿主时序错乱 / 过期消息）
      // 就不开执行账 —— 否则 idle 状态会留下执行中的工具，两份账也不一致。
      let mut matched = false
      for pending in state.pending_tool_calls {
        if pending.id == call.id {
          matched = true
          break
        }
      }
      if !matched {
        return state
      }
      let (tree, node) = @trace.append_node(
        state.trace,
        state.trace.tip_id,
        @trace.ToolCallNode,
        @trace.Pending,
        call.name + " " + call.arguments,
        now,
        detail=call.arguments,
        meta=[("tool", call.name)],
      )
      {
        ..state,
        trace: tree,
        open_tool_node_ids: state.open_tool_node_ids.insert(call.id, node.id),
        executing: state.executing.add([{ call, started_at: now, }]),
      }
    }
    @action.ToolProgress(data) => {
      // 工具不在跑时的 progress 丢弃：那是过期消息。
      if !state.open_tool_node_ids.contains(data.tool_call_id) {
        return state
      }
      {
        ..state,
        tool_progress: state.tool_progress.insert(data.tool_call_id, {
          tool_call_id: data.tool_call_id,
          content: data.content,
        }),
      }
    }
    @action.ToolResult(result) => {
      // 重复的 toolResult 静默忽略：正常情况下不该走到这里（llm.done 已经
      // 把重复 id 改掉了）。丢了工具结果消息序列就非法，所以判重要在这一层。
      let mut duplicate = false
      for message in state.messages {
        match message.tool_result_id() {
          Some(id) => if id == result.tool_call_id { duplicate = true }
          None => ()
        }
      }
      if duplicate {
        return state
      }
      // **无主结果拒收**：id 不在当前批次的待配对清单里（宿主发错了 id、
      // 过期消息、或恶意注入）——追加进 messages 会让下一轮请求变成
      // 「有结果无调用」的非法序列。P4 的内核侧执行点：宁丢勿错。
      let mut matched = false
      for call in state.pending_tool_calls {
        if call.id == result.tool_call_id {
          matched = true
          break
        }
      }
      if !matched {
        return state
      }
      let open_id = state.open_tool_node_ids.get(result.tool_call_id)
      let text = @message.contents_text(result.content)
      let mut trace = state.trace
      // **失败时 attempt 节点本身要标成 error**，不是 ok：轨迹渲染靠兄弟节点的
      // status 判断要不要画分叉，失败时它是 error 节点挂在 attempt 下面，
      // 若父节点还显示 ok，两边自相矛盾。
      match open_id {
        Some(id) =>
          trace = @trace.patch_node(
            trace,
            id,
            status=if result.is_error { @trace.Errored } else { @trace.Ok },
            ended_at=now,
          )
        None => ()
      }
      // 工具失败也是一个 error 节点（同样不推进 tip），成功才是 tool.result。
      let (tree, node) = if result.is_error {
        @trace.append_node(
          trace,
          open_id,
          @trace.ErrorNode,
          @trace.Errored,
          @message.contents_text(result.content),
          now,
          detail=text,
          message=@message.ToolResultMsg(result),
          meta=[("tool", result.tool_name)],
          ended_at=now,
        )
      } else {
        @trace.append_node(
          trace,
          open_id,
          @trace.ToolResultNode,
          @trace.Ok,
          @common.summarize(text),
          now,
          detail=text,
          message=@message.ToolResultMsg(result),
          meta=[("tool", result.tool_name)],
          ended_at=now,
        )
      }
      // 耗时：`ToolStart` 打的点在 trace 节点上，这是唯一同时拿到
      // 「开始时刻」与「结束时刻」的地方。取完再删。
      let started_at = match open_id {
        Some(id) =>
          match state.trace.nodes.get(id) {
            Some(node) => Some(node.created_at)
            None => None
          }
        None => None
      }
      let tool_timings = match started_at {
        Some(start) =>
          if now >= start {
            state.tool_timings.insert(result.tool_call_id, now - start)
          } else {
            state.tool_timings
          }
        None => state.tool_timings
      }
      {
        ..state,
        trace: tree,
        open_tool_node_ids: state.open_tool_node_ids.remove(result.tool_call_id),
        tool_progress: state.tool_progress.remove(result.tool_call_id),
        // 工具数加一：step.end 的标签要写「这一步跑了几个工具」，
        // 而 tool.batch.done 到来时容器已经关了 —— 所以得在每个 result 上累积。
        step_tool_calls: state.step_tool_calls + 1,
        tool_timings,
        error_node_id: if result.is_error {
          Some(node.id)
        } else {
          state.error_node_id
        },
        executing: state.executing.filter(tool => {
          tool.call.id != result.tool_call_id
        }),
        pending_tool_calls: state.pending_tool_calls.filter(call => {
          call.id != result.tool_call_id
        }),
        messages: state.messages.add([@message.ToolResultMsg(result)]),
      }
    }
    @action.ToolBatchDone(_count) => {
      if state.phase != @common.CallingTools {
        return state
      }
      // **内核侧撤销（批次收尾）**：宿主报告批次结束，但还有没交结果的调用
      // （宿主崩溃 / 无钩子的 effect 表 / 时序错乱）——内核为孤儿合成失败
      // 结果。P1/P4 不依赖宿主自觉。
      let resolved_messages = resolve_orphan_tool_calls(state, now)
      let mut open_tools = state.open_tool_node_ids
      let mut progress = state.tool_progress
      for call in state.pending_tool_calls {
        open_tools = open_tools.remove(call.id)
        progress = progress.remove(call.id)
      }
      let with_resolved = {
        ..state,
        messages: resolved_messages,
        pending_tool_calls: [],
        executing: [],
        open_tool_node_ids: open_tools,
        tool_progress: progress,
      }
      // **用户中断贯穿到了批次末尾**：abort.request 已把标志立起来，但工具批次
      // 还是正常跑完了（effect 侧没有 should_abort 钩子，或中断点恰好落在最后
      // 一条工具之后）。这里内核显式收工：不再起下一步 LLM 调用 —— 那一步反正
      // 会被 should_abort 立刻掐断，只会多烧一次请求、树上多一个 aborted 节点。
      // 撤销语义（每个 toolCall 都有结果）已由 tool.result 层保证。
      if state.aborted {
        let closed = close_step_node(with_resolved, now, @trace.Aborted)
        let parent_id = match state.open_turn_node_id {
          Some(id) => Some(id)
          None => closed.trace.tip_id
        }
        let (tree, _node) = @trace.append_node(
          closed.trace,
          parent_id,
          @trace.StopNode,
          @trace.Ok,
          "用户中断",
          now,
          detail="用户在工具批次执行期间中断，批次跑完后收工。",
          meta=[
            ("kind", @common.LlmErrorKind::Aborted.name()),
            ("cause", @common.CauseUser.name()),
          ],
          ended_at=now,
        )
        return {
          ..closed,
          trace: tree,
          phase: @common.Idle,
          error: Some("用户中断"),
          error_kind: Some(@common.Aborted),
          retrying: false,
          streaming_text: "",
          thinking_text: "",
          executing: [],
          stop_reason: Some(@common.StopReason::Aborted),
          stop_cause: Some(@common.CauseUser),
          stop_cause_detail: Some(@common.stop_cause_text(@common.CauseUser)),
          llm_attempts: 0,
        }
      }
      // 工具跑完 = 这个 step 的区间结束了（LLM 调用 + 它的工具批次都齐了）。
      let closed = close_step_node(with_resolved, now, @trace.Ok)
      if max_turns_reached(state) {
        // 撞上限：留一个 stop 节点（推进 tip），这样「为什么停了」也在树上。
        let parent_id = match state.open_turn_node_id {
          Some(id) => Some(id)
          None => state.trace.tip_id
        }
        let (tree, _node) = @trace.append_node(
          closed.trace,
          parent_id,
          @trace.StopNode,
          @trace.Ok,
          "已达单回合上限（" + state.turns.to_string() + " 轮）",
          now,
          ended_at=now,
        )
        let detail = "已达单回合轮数上限（" +
          state.turns.to_string() +
          " 轮 LLM 调用），停止。"
        {
          ..closed,
          trace: tree,
          phase: @common.Idle,
          error: Some(detail),
          error_kind: None,
          stop_reason: Some(@common.MaxTurns),
          stop_cause: Some(@common.CauseMaxTurns),
          stop_cause_detail: Some(
            @common.stop_cause_text(@common.CauseMaxTurns),
          ),
          llm_attempts: 0,
        }
      } else {
        // 工具批次结束 = 这一步结束，重试计数归零（下一步又从第 1 次尝试开始）。
        // 相位留在 thinking：接线看到它会发 step.start（然后 agent.run）。
        {
          ..closed,
          phase: @common.Thinking,
          streaming_text: "",
          thinking_text: "",
          llm_attempts: 0,
        }
      }
    }
    // ── 落盘游标 ──
    @action.SessionPersisted(up_to_seq) =>
      {
        ..state,
        persisted_seq: if up_to_seq > state.persisted_seq {
          up_to_seq
        } else {
          state.persisted_seq
        },
      }
    // ── 会话恢复 ──
    @action.SessionRestored(data) => {
      let tool_names : Array[String] = []
      for tool in data.tools {
        tool_names.push(tool.name)
      }
      // 用 create_initial_state 重建一份「干净的」state（流式缓冲 / 队列 /
      // 打开中的容器 / 临时 hashmap 全是新的），再把恢复出来的字段盖上去。
      let base = @state.create_initial_state({
        system_prompt: data.prompt.system_prompt,
        provider_name: data.model.provider,
        model_id: data.model.model_id,
        thinking_level: data.model.thinking_level,
        tool_names,
        max_turns: state.max_turns,
        max_llm_attempts: state.max_llm_attempts,
        llm_timeout_ms: state.llm_timeout_ms,
        session_id: data.trace.session_id,
        cwd: state.cwd,
        session_path: state.session_path,
        trace: Some(@trace.recompute_tip(data.trace)),
      })
      let restored = {
        ..base,
        prompt: {
          system_prompt: data.prompt.system_prompt,
          tools: data.tools,
          head_tools: Some(data.prompt.tools),
          // transcript 里已经声明过「当前」这份（中途变更的 system 消息也在 messages 里）。
          declared_tools: data.tools,
          seeded: true,
        },
        messages: data.messages.copy(),
        trace_begun: true,
        compact_settings: state.compact_settings,
        persisted_seq: data.persisted_seq,
        // 会话累计从文件带回（含被 compact 吞掉的历史 + 每次摘要调用）；
        // usage（末步）保持 None —— 本进程还没调过模型。
        session_usage: data.usage,
        total_steps: @trace.trace_stats(data.trace).steps,
        // 界面保留「在哪一页 / 折叠没折叠」，但滚动与面板归零：
        // 刚换了一份对话，旧的视口位置没有意义。
        ui: {
          page: state.ui.page,
          expanded: state.ui.expanded,
          chat_scroll: 0,
          trace_scroll: 0,
          picker: None,
        },
      }
      apply_model_spec(restored, data.model)
    }
    // ── 工具集变更 ──
    @action.ToolsChanged(tools) => {
      let tool_names : Array[String] = []
      for tool in tools {
        tool_names.push(tool.name)
      }
      // 老状态（没有 head_tools）首次变更时，把**变更前**那批留作 head；
      // 否则 head 会跟着新工具集走，前缀立刻作废。
      let head_tools = match state.prompt.head_tools {
        Some(head) => Some(head)
        None => Some(state.prompt.tools)
      }
      { ..state, prompt: { ..state.prompt, tools, head_tools, }, tool_names, }
    }
    // ── 会话 ──
    @action.ConversationReset(data) => {
      let session_id = match data.session_id {
        Some(id) => id
        None => state.trace.session_id
      }
      let session_path = match data.session_path {
        Some(path) => path
        None => state.session_path
      }
      let tool_names : Array[String] = []
      for tool in state.prompt.tools {
        tool_names.push(tool.name)
      }
      let options : @state.InitialStateOptions = {
        system_prompt: state.prompt.system_prompt,
        provider_name: state.model.provider,
        model_id: state.model.model_id,
        thinking_level: state.model.thinking_level,
        tool_names,
        max_turns: state.max_turns,
        max_llm_attempts: state.max_llm_attempts,
        llm_timeout_ms: state.llm_timeout_ms,
        session_id,
        cwd: state.cwd,
        session_path,
        trace: None,
      }
      let fresh = @state.create_initial_state(options)
      {
        ..fresh,
        // 保留装载好的两块（会话级的，不是对话级的）。
        prompt: state.prompt,
        model: state.model,
        compact_settings: state.compact_settings,
        persisted_seq: state.persisted_seq,
      }
    }
    // ── 压缩 ──
    @action.CompactRequest(reason) => {
      // 守卫一：压缩期间不能再来一次 —— 两条摘要基于同一份历史生成，
      // 后写的覆盖先写的，白花钱还丢信息。
      // 守卫二：环在跑时不许压 —— 压缩整份换掉 messages，而正在流的那条请求
      // 回来时看到的已经不是它请求的那份历史，`tool.result` 更会找不到它的 id。
      if state.compacting || state.phase != @common.Idle {
        return { ..state, compact_requested: false, }
      }
      let settings = @compact.effective_settings(
        state.compact_settings,
        state.model.context_window,
      )
      let plan = @compact.plan_cut(state.messages, settings.keep_recent_tokens)
      // **先开 pending 再等结果**，而不是等压缩完才开：那样中途挂掉就什么都没有，
      // 而「开始压缩了」这个事实本身就该留在树上。
      let (tree, node) = @trace.append_node(
        state.trace,
        state.trace.tip_id,
        @trace.CompactNode,
        @trace.Pending,
        reason.text(),
        now,
        meta=[("reason", reason.name())],
      )
      {
        ..state,
        trace: tree,
        compacting: true,
        compact_requested: true,
        compact_reason: Some(reason),
        compact_plan: plan,
        open_compact_node_id: Some(node.id),
      }
    }
    @action.CompactDone(data) => {
      if !state.compacting {
        return state
      }
      let reason = state.compact_reason.unwrap_or(@compact.Manual)
      let why = reason.text()
      let nothing = data.summarized_count == 0
      let label = if nothing {
        why + "压缩：没什么可压的"
      } else {
        why +
        "压缩：" +
        data.summarized_count.to_string() +
        " 条 → " +
        data.kept_count.to_string() +
        " 条"
      }
      // **就地改写**那个 pending 节点（不另开一个）：压缩从头到尾就是一个节点。
      // 它从 pending 变成 ok，于是推进 tip —— 压缩之后的那条线是从摘要开始的。
      let mut trace = state.trace
      match state.open_compact_node_id {
        Some(id) =>
          trace = @trace.patch_node(
            trace,
            id,
            status=@trace.Ok,
            label~,
            detail=data.summary,
            meta=[
              ("reason", reason.name()),
              ("summarized", data.summarized_count.to_string()),
              ("kept", data.kept_count.to_string()),
              ("tokensBefore", data.tokens_before.to_string()),
            ],
            ended_at=now,
          )
        None => ()
      }
      let usage = match data.usage { // 末步 = 摘要那次（与现状一致）
        Some(usage) => Some(usage)
        None => state.usage
      }
      let session_usage = match data.usage {
        Some(usage) => @message.add_usage(state.session_usage, usage)
        None => state.session_usage
      }
      {
        ..state,
        trace,
        compacting: false,
        compact_requested: false,
        compact_reason: None,
        compact_plan: None,
        open_compact_node_id: None,
        messages: data.messages,
        usage,
        session_usage,
        last_compaction: Some({
          reason,
          summarized_count: data.summarized_count,
          kept_count: data.kept_count,
          tokens_before: data.tokens_before,
          usage: data.usage,
        }),
        // 只有真的换过历史才推进 epoch：落盘器据此写一条 `compact` 记录。
        compaction_epoch: if nothing {
          state.compaction_epoch
        } else {
          state.compaction_epoch + 1
        },
        // 压缩成功**不碰** error / stop_reason / stop_cause：它不是「一轮对话的结果」。
      }
    }
    @action.CompactFailed(data) => {
      if !state.compacting {
        return state
      }
      let node_id = state.open_compact_node_id
      let mut trace = state.trace
      match node_id {
        Some(id) =>
          trace = @trace.patch_node(
            trace,
            id,
            status=@trace.Errored,
            ended_at=now,
          )
        None => ()
      }
      let (tree, error_node) = @trace.append_node(
        trace,
        node_id,
        @trace.ErrorNode,
        @trace.Errored,
        data.error,
        now,
        detail=data.error,
        meta=[("kind", "compact-error"), ("cause", "compact-error")],
        ended_at=now,
      )
      {
        ..state,
        trace: tree,
        compacting: false,
        compact_requested: false,
        compact_reason: None,
        compact_plan: None,
        open_compact_node_id: None,
        // messages 一个字都不动：半截摘要进历史比不压糟糕得多。
        error: Some(data.error),
        error_node_id: Some(error_node.id),
        error_kind: None,
        stop_reason: None,
        stop_cause: Some(@common.CauseCompactError),
        stop_cause_detail: Some(
          @common.stop_cause_text(@common.CauseCompactError),
        ),
      }
    }
    @action.CompactSettingsChanged(settings) =>
      { ..state, compact_settings: settings, }
    // ── UI 事件 ──
    //
    // 只换 state.ui：树上不开节点、计数器不动、相位不动 —— 这就是
    // 「不落轨迹文件」的实现方式，落盘器按树写，树上没有的东西写不出来。
    @action.Ui(event) => transition_ui(state, event)
  }
}

///|
/// LLM 失败落在工具批次中间时，为每个**还没有结果**的孤儿调用合成一条
/// 失败 toolResult 并追加进 messages；返回修补后的消息数组。
/// 非 CallingTools 阶段（或没有孤儿）原样返回。
/// 
/// 这是 P1/P4（结果配对与协议合法）的内核侧执行点：无论宿主 effect 是否
/// 补过结果，经过这条迁移后 messages 都不会留下无主调用。
fn resolve_orphan_tool_calls(
  state : @state.AgentState,
  now : Int64,
) -> Array[@message.Message] {
  if state.phase != @common.CallingTools {
    return state.messages
  }
  let mut messages = state.messages
  for call in state.pending_tool_calls {
    let mut has_result = false
    for message in state.messages {
      match message.tool_result_id() {
        Some(id) => if id == call.id { has_result = true }
        None => ()
      }
    }
    if !has_result {
      messages = messages.add([
        @message.ToolResultMsg({
          tool_call_id: call.id,
          tool_name: call.name,
          content: [@message.Text("中断，未执行")],
          is_error: true,
          timestamp: now,
        }),
      ])
    }
  }
  messages
}
