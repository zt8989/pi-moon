// 真实 provider 的 effect 表：用 faceoff 的线协议 + moonbitlang/async 的 HTTP 客户端。
//
// 分工：
//   - `Settings` 负责 baseUrl → /chat/completions 的拼接与凭证字段；
//   - `parse_sse_line` 负责 SSE 协议（文本 / 思考 / usage / finish / done）；
//   - 本文件补上 agent 需要的两样：**messages 历史**（`request.mbt`）与
//     **delta.tool_calls**（`sse.mbt`）；
//   - 传输走 `@http.post_stream`；读取受两道上限约束（#62）：
//     「无模型事件的空闲」（心跳/空行/空包不续命）与可选的总时长硬顶；
//     等响应头（TTFT）与读行同一套守卫，网关收下请求不回头也不再见无限等。

///|
/// 渲染钩子：provider 在**流还在跑的时候**把增量交出去。
///
/// 这是「边收边画」的正门 —— `Dispatch` 是同步的（当场归约），没法 await 一个写终端；
/// 而 effect 本身是异步的，所以把输出留给这里。默认是空实现。
pub(all) struct ProviderHooks {
  on_content : async (String) -> Unit
  on_thinking : async (String) -> Unit
  /// 工具执行中的增量（工具名，当前**全文**）。只对 shell 工具有意义。
  on_tool_progress : async (String, Array[@message.Content]) -> Unit
  /// 用户按了 Esc。
  ///
  /// 中断必须由 effect 自己发起：`Dispatch.send()` 是同步的，界面没有别的办法
  /// 在一条流跑到一半时把「停止」送进环里。effect 在分片边界查这个谓词，
  /// 真就回一条 `llm.failed(kind=aborted)` —— 半截输出不会进 messages。
  ///
  /// 默认恒为 `false`：一次性 CLI 与测试的行为一个字都不变。
  should_abort : () -> Bool
  /// 本回合没人在看（per-turn 自主收尾开关）。
  ///
  /// 语义仿 `should_abort`：谓词由调用方提供，effect 只在**组装请求时**问
  /// 一次 —— 真则在请求尾部附一句 system note（见 `unattended_note`），假则
  /// 请求体与不带机制时逐字节相同。不新增内核 action、不新增 state 字段、
  /// 不进 `state.messages`与会话文件；head（`state.prompt.system_prompt`）
  /// 永远不动。Web 桥在「最后一个读者离开且回合仍在跑」时置真、新回合开工
  /// 按当时读者重估、回合结束清零；headless 恒真。
  ///
  /// 默认恒为 `false`。
  unattended : () -> Bool
  /// 一个**安全的外部 action 入口**。
  ///
  /// effect 在流的分片边界 / 每条工具之前调它，界面在这里把「用户在生成中敲的
  /// 话」（`QueueInput`）送进环上。为什么不让界面直接 `Agent::send`：driver 正在
  /// 这条 effect 里 await，另一个任务调 `send` 会把 deferred 队列里排着的 effect
  /// 拉起来并发跑（两条流同时写一份 state）。
  ///
  /// 默认空实现：只是多一次同步调用。
  on_tick : async (@runtime.Dispatch) -> Unit
}

///|
pub fn noop_hooks() -> ProviderHooks {
  {
    on_content: async fn(_) { () },
    on_thinking: async fn(_) { () },
    on_tool_progress: async fn(_, _) { () },
    should_abort: fn() { false },
    unattended: fn() { false },
    on_tick: async fn(_) { () },
  }
}

///|
/// 本回合没人在看时附在请求尾部的一句：oppi 式自主收尾。只说工作方式，
/// 不覆盖任务事实 —— 也不能进 system head（前缀缓存靠 head 逐字节不动），
/// 只在请求尾部出现，切换只发生在读者增减时刻。
pub let unattended_note : String =
  "You are running unattended: no one will answer questions or confirm choices, so work until the task is complete, " +
  "verify the result yourself (run the relevant checks), and end with a concise summary of what changed and what you verified."

///|
/// 一次流式调用。
///
/// 所有失败都变成 `LlmFailed` action —— effect 表不把异常抛回环上，因为「重试还是收工」
/// 是 reducer 的判断。只有 dispatch 自身的预算错误会继续往上抛。
async fn stream_completion(
  resolved : ResolvedProvider,
  state : @state.AgentState,
  options : ChatOptions,
  hooks : ProviderHooks,
  dispatch : @runtime.Dispatch,
) -> Unit {
  dispatch.send(@action.LlmStarted)
  // per-turn 自主收尾：真 → 请求尾部附一句 system note。放尾部而不是拼进
  // head：OpenAI-compat 的自动前缀缓存要求前缀逐字节相同，尾部追加让 head
  // 与全部历史仍命中缓存，只有新尾巴计费。
  let system_note = if (hooks.unattended)() { unattended_note } else { "" }
  let body = build_request_body(resolved, state, options, true, system_note~).stringify()
  // 预算式降级的一次性提示（纯函数 body 生成器留下的）。
  let notice = take_thinking_notice()
  if !notice.is_empty() {
    @sys.write_err(notice + "\n") catch { _ => () }
  }
  // 两张截止表从请求发出起算（#62）：TTFT 与读行共用，报错文案也用它算耗时。
  let clock : CallClock = {
    started_at: @async.now(),
    idle_ms: options.idle_timeout_ms,
    total_ms: options.max_call_time_ms,
  }
  let url = resolved.protocol.url(resolved.base_url)
  let headers = request_headers(resolved.protocol, resolved.api_key, resolved.model.headers)
  let client = @http.post_stream(url, headers~) catch {
    err => {
      dispatch.send(
        @action.LlmFailed({
          error: llm_error_context(
            resolved,
            clock.started_at,
            attempts=state_attempts(state),
          ) +
          "transport error: " +
          err.to_string(),
          kind: @common.Network,
          node_id: None,
          cause: None,
        }),
      )
      return
    }
  }
  defer client.close()
  let response = try {
    client.write(body)
    // 等响应头也在守卫内（#62）：网关收下请求不回头（上游排队/挂起）时，
    // 这里就报超时走重试，而不是无限等；中断同样生效（与压缩路径同源）。
    match end_request_guarded(client, clock, hooks.should_abort) {
      GotHead(response) => response
      HeadAborted => {
        dispatch.send(abort_failure())
        return
      }
      HeadIdleTimeout => {
        dispatch.send(
          @action.LlmFailed({
            error: llm_timeout_error(
              resolved,
              clock,
              attempts=state_attempts(state),
              kind="响应头超时（TTFT）：\{fmt_seconds(options.idle_timeout_ms)}s 内未收到响应头",
              hint=hint_ttft(),
            ),
            kind: @common.Timeout,
            node_id: None,
            cause: Some(@common.CauseTimeout),
          }),
        )
        return
      }
      HeadTotalTimeout => {
        dispatch.send(total_timeout_failure(resolved, clock, state))
        return
      }
    }
  } catch {
    err => {
      dispatch.send(
        @action.LlmFailed({
          error: llm_error_context(
            resolved,
            clock.started_at,
            attempts=state_attempts(state),
          ) +
          "transport error: " +
          err.to_string(),
          kind: @common.Network,
          node_id: None,
          cause: None,
        }),
      )
      return
    }
  }
  if response.code < 200 || response.code >= 300 {
    // 错误体也要按 UTF-8 解码（不要用 raw bytes 强转）；读取也套上限 ——
    // 对端不读完就挂住时不能再开一个无限等（评审 m5）。
    let text = @async.with_timeout(
      options.idle_timeout_ms,
      async fn() { client.read_all().text() },
    ) catch { _ => "" }
    let (failure, kind) = http_failure(resolved.protocol, response.code, text)
    dispatch.send(
      @action.LlmFailed({
        error: llm_error_context(
          resolved,
          clock.started_at,
          attempts=state_attempts(state),
        ) + failure,
        kind,
        node_id: None,
        cause: None,
      }),
    )
    return
  }
  let accumulator = StreamAccumulator::new()
  // 「无进度空闲」截止点：只有模型事件才续命（#62 的核心修法）。
  let mut progress_deadline = clock.initial_progress_deadline()
  while !accumulator.done {
    // 先给界面一个安全点：生成中敲的话在这里入队，下一步 / 批次结束时投递。
    (hooks.on_tick)(dispatch)
    // 中断在**分片边界**生效：已经收到的字照常进 state，并按 ela / pi 的做法
    // 作为一条 `stop_reason=aborted` 的 assistant 消息保留下来 —— 用户看到自己
    // 停在哪，下一轮模型也知道自己说过什么。
    if (hooks.should_abort)() {
      match aborted_part(accumulator, resolved.model) {
        Some(part) =>
          dispatch.send(@action.LlmDone({ message: part, node_id: None, }))
        None => dispatch.send(abort_failure())
      }
      return
    }
    let outcome = read_line_guarded(
      client,
      clock,
      progress_deadline,
      hooks.should_abort,
    ) catch {
      err => {
        let message = err.to_string()
        dispatch.send(
          @action.LlmFailed({
            error: llm_error_context(
              resolved,
              clock.started_at,
              attempts=state_attempts(state),
            ) +
            "stream error: " +
            message,
            kind: classify_transport(message),
            node_id: None,
            cause: None,
          }),
        )
        return
      }
    }
    let line = match outcome {
      GotLine(line) => line
      StreamEof => break
      GuardAborted => {
        // 轮询查到中断：与分片边界同一套收工 —— 半截回复保留，一个字都没
        // 收到才报 aborted 失败。
        match aborted_part(accumulator, resolved.model) {
          Some(part) =>
            dispatch.send(@action.LlmDone({ message: part, node_id: None, }))
          None => dispatch.send(abort_failure())
        }
        return
      }
      GuardIdleTimeout => {
        dispatch.send(
          @action.LlmFailed({
            error: llm_timeout_error(
              resolved,
              clock,
              attempts=state_attempts(state),
              kind="空闲超时：\{fmt_seconds(clock.idle_ms)}s 内没有任何模型事件（心跳/空行/空包不续命）",
              hint=hint_idle(),
            ),
            kind: @common.Timeout,
            node_id: None,
            cause: Some(@common.CauseTimeout),
          }),
        )
        return
      }
      GuardTotalTimeout => {
        dispatch.send(total_timeout_failure(resolved, clock, state))
        return
      }
    }
    let outcome = accumulator.apply_protocol_line(resolved.protocol, line)
    // 流中 error（OpenRouter 中途报错形态）：立即收工走正常报错路径，
    // 不等 idle 到点（评审 m8）。
    match outcome.upstream_error {
      Some(message) => {
        dispatch.send(
          @action.LlmFailed({
            error: llm_error_context(
              resolved,
              clock.started_at,
              attempts=state_attempts(state),
            ) +
            "上游流中报错：" +
            message,
            kind: classify_upstream_error(message),
            node_id: None,
            cause: None,
          }),
        )
        return
      }
      None => ()
    }
    // 只有模型事件给 idle 截止点续命：心跳注释、空行、无载荷 chunk 照样
    // 到达（连接活着），但不推进进度 —— 网关上游死后靠这类字节保活时，
    // 截止点照样到点（#62 的根因修法）。
    if outcome.progress {
      progress_deadline = @async.now() + clock.idle_ms.to_int64()
    }
    match outcome.delta {
      // 流中失败（anthropic 的 `error` 事件）：半截增量不进 messages，直接按
      // 类别走重试 / 收工；#59 上下文前缀与 openai 侧同一口径。
      DeltaError(text, kind) => {
        dispatch.send(
          @action.LlmFailed({
            error: llm_error_context(
              resolved,
              clock.started_at,
              attempts=state_attempts(state),
            ) + text,
            kind,
            node_id: None,
            cause: None,
          }),
        )
        return
      }
      DeltaContent(fragment) => {
        (hooks.on_content)(fragment)
        dispatch.send(@action.LlmDelta(fragment))
      }
      DeltaReasoning(fragment) => {
        (hooks.on_thinking)(fragment)
        dispatch.send(@action.LlmThinking(fragment))
      }
      DeltaNone => ()
    }
  }
  if accumulator.is_truncated() {
    dispatch.send(
      @action.LlmFailed({
        error: llm_error_context(
          resolved,
          clock.started_at,
          attempts=state_attempts(state),
        ) + truncation_error(resolved.protocol),
        kind: @common.Network,
        node_id: None,
        cause: None,
      }),
    )
    return
  }
  let part = accumulator.to_assistant_part(resolved.model)
  dispatch.send(@action.LlmDone({ message: part, node_id: None, }))
}

///|
/// 流截断的报错文案按协议：openai 等 finish/[DONE]，anthropic 等 message_stop。
fn truncation_error(protocol : Protocol) -> String {
  match protocol {
    OpenaiCompletions => "stream ended before finish/[DONE]"
    AnthropicMessages => "stream ended before message_stop"
  }
}

///|
/// 用户中断的 `llm.failed`。`Aborted` 不可重试，因此它一定收工。
fn abort_failure() -> @action.AgentAction {
  @action.LlmFailed({
    error: "用户中断",
    kind: @common.Aborted,
    node_id: None,
    cause: Some(@common.CauseUser),
  })
}

///|
/// 当前尝试序号（第 N 次尝试 / 上限 M）：重试由内核计（`llm_attempts`，
/// 1 起步），effect 只读不写。
fn state_attempts(state : @state.AgentState) -> (Int32, Int32) {
  let n = if state.llm_attempts < 1 { 1 } else { state.llm_attempts.to_int() }
  (n, state.max_llm_attempts.to_int())
}

///|
/// 报错公共上下文（#59 口径）：provider/model、第几次尝试、已等多久。
fn llm_error_context(
  resolved : ResolvedProvider,
  started_at : Int64,
  attempts? : (Int32, Int32),
) -> String {
  let elapsed_s = (@async.now() - started_at).to_double() / 1000.0
  let tail = match attempts {
    Some((n, m)) =>
      "（\{resolved.provider_name}/\{resolved.model.id} 第 \{n}/\{m} 次尝试，已等 \{elapsed_s}s）："
    None =>
      "（\{resolved.provider_name}/\{resolved.model.id}，已等 \{elapsed_s}s）："
  }
  tail
}

///|
/// 毫秒 → 秒文案（`600 → "0.6"`，`120000 → "120"`）。CLI 单位是秒（B1），
/// 面向用户的文案统一用秒。
fn fmt_seconds(ms : Int32) -> String {
  (ms.to_double() / 1000.0).to_string()
}

///|
/// 按守卫分流的调参提示（评审 m1）：idle 超时只提 idle；总时长超限只提
/// 硬顶；TTFT 说明它与流上空闲共用同一预算。
fn hint_idle() -> String {
  "可调大 --idle-timeout <秒>（可小数）"
}

///|
fn hint_ttft() -> String {
  "可调大 --idle-timeout <秒>（可小数；TTFT 与流上空闲共用这一预算）"
}

///|
fn hint_total() -> String {
  "可调大 --max-call-time <秒>（可小数）或设 0 关闭"
}

///|
/// 超时类报错：kind 一律 Timeout（可重试，内核按原口径重试 2 次），
/// 文案带 provider/model/尝试/耗时 + 按守卫分流的调参提示（#59 口径）。
fn llm_timeout_error(
  resolved : ResolvedProvider,
  clock : CallClock,
  attempts? : (Int32, Int32),
  kind~ : String,
  hint~ : String,
) -> String {
  llm_error_context(resolved, clock.started_at, attempts?) + kind + "；" + hint
}

///|
/// 总时长超限的 LlmFailed：`--max-call-time` 的硬顶到了。注意是**每次
/// 尝试**各一份预算（重试后重新起算），受 `max_llm_attempts` 约束不会
/// 死循环，但硬顶过低时每次尝试都会被同样的方式挥掉。
fn total_timeout_failure(
  resolved : ResolvedProvider,
  clock : CallClock,
  state : @state.AgentState,
) -> @action.AgentAction {
  @action.LlmFailed({
    error: llm_timeout_error(
      resolved,
      clock,
      attempts=state_attempts(state),
      kind="总时长超限：--max-call-time \{fmt_seconds(clock.total_ms)}s 已到（真实增量持续到达也会被硬顶；按每次尝试计）",
      hint=hint_total(),
    ),
    kind: @common.Timeout,
    node_id: None,
    cause: Some(@common.CauseTimeout),
  })
}

///|
/// 这一行算不算「模型事件」的判定已并入 `StreamAccumulator::apply_line`
/// （`ApplyOutcome.progress`，见 `sse.mbt`）：载荷 JSON 只解析一次，
/// 进度口径与工具分片 / usage 记账同源。

///|
/// 中断时的半截消息：有正文就保留，没有就回 `None`（走 `llm.failed`）。
///
/// **必须剥掉 toolCall 块**：流被掐断时参数 JSON 只写了一半，而一条带 toolCall
/// 的 assistant 消息后面若没有对应的 toolResult，下一轮请求就是非法的消息序列。
/// 正文（text / thinking）没这个问题。
fn aborted_part(
  accumulator : StreamAccumulator,
  model : PiModelInfo,
) -> @message.AssistantPart? {
  let part = accumulator.to_assistant_part(model)
  let kept : Array[@message.Content] = []
  for block in part.content {
    match block {
      @message.ToolCallBlock(_) => ()
      _ => kept.push(block)
    }
  }
  if kept.is_empty() {
    None
  } else {
    Some({ ..part, content: kept, stop_reason: "aborted", })
  }
}

///|
/// 读一行，套**空闲**超时（不是总时长）：长生成跑多久都不受限，卡的是「多久没数据」。
async fn read_sse_line(client : @http.Client, timeout_ms : Int32) -> String? {
  @async.with_timeout(timeout_ms, async fn() { client.read_until("\n") })
}

///|
/// 一次 LLM 调用的两张截止表：请求发出时刻 + 空闲上限 + 可选总时长上限（#62）。
priv struct CallClock {
  started_at : Int64
  idle_ms : Int32
  /// 0 = 不限总时长（默认）。
  total_ms : Int32
}

///|
/// 下一个「无进度空闲」截止点。进度会把它推到「当下 + idle_ms」。
fn CallClock::initial_progress_deadline(self : CallClock) -> Int64 {
  self.started_at + self.idle_ms.to_int64()
}

///|
/// 总时长截止点；未启用（`total_ms == 0`）返回 None。
fn CallClock::total_deadline(self : CallClock) -> Int64? {
  if self.total_ms > 0 {
    Some(self.started_at + self.total_ms.to_int64())
  } else {
    None
  }
}

///|
/// 守卫后的读行结果：超时不再是异常，与「读到行 / EOF / 中断」同列，
/// 调用方才能各给各的报错文案（#62）。
priv enum LineOutcome {
  GotLine(String)
  StreamEof
  GuardAborted
  GuardIdleTimeout
  GuardTotalTimeout
}

///|
/// 守卫后的等响应头（TTFT）结果。
priv enum HeadOutcome {
  GotHead(@http.Response)
  HeadAborted
  HeadIdleTimeout
  HeadTotalTimeout
}

///|
/// 两个截止点里更近的那个，换算成 `with_timeout` 的毫秒数。
/// 调用前已排除「已过期」：这里结果恒为正，且不超 Int32 范围
/// （两张截止点都从 `started_at + 上限` 起算，上限是 Int32）。
fn guard_bound_ms(clock : CallClock, progress_deadline : Int64) -> Int32 {
  let now = @async.now()
  let mut bound = progress_deadline - now
  match clock.total_deadline() {
    Some(deadline) => {
      let total_remaining = deadline - now
      if total_remaining < bound {
        bound = total_remaining
      }
    }
    None => ()
  }
  bound.to_int()
}

///|
/// 到点的是哪张截止表（读行 / 响应头两处共用的定性，评审 m6：
/// `guard_decide_timeout` 不再借用 `LineOutcome` 的变体）。
priv enum TimeoutHit {
  Idle
  Total
}

///|
/// 超时定性：界到点时看越过的是哪张截止点（总时长优先，两个同时越过的
/// 场景报总时长 —— 那是更硬的那条）。
fn guard_decide_timeout(clock : CallClock) -> TimeoutHit {
  let at = @async.now()
  match clock.total_deadline() {
    Some(deadline) => if at >= deadline { return Total }
    None => ()
  }
  Idle
}

///|
/// 读一行 SSE，受两道上限约束（#62）：
///
/// - **无进度空闲**：`idle_ms` 内没有任何模型事件就掐 —— 心跳注释、空行、
///   无载荷 chunk 不算事件（`line_is_progress`），不会续命。修前是「每读到
///   一行就重置一次 idle」，网关在上游死后靠 keepalive 字节保活，idle 就
///   永远不触发，回合循环无限挂起（#62 的复现路径）。
/// - **总时长**（可选，`--max-call-time`）：防「真实增量持续到来但永不收尾」
///   的合法却无限拖长的流（#59 的兜底）。
///
/// 中断照旧在等待中生效（轮询在 `read_sse_line_or_abort` 里）。
/// transport 错误原样向上抛，调用方按网络错误分类。
async fn read_line_guarded(
  client : @http.Client,
  clock : CallClock,
  progress_deadline : Int64,
  should_abort : () -> Bool,
) -> LineOutcome {
  let now = @async.now()
  match clock.total_deadline() {
    Some(deadline) => if now >= deadline { return GuardTotalTimeout }
    None => ()
  }
  if now >= progress_deadline {
    return GuardIdleTimeout
  }
  let outcome = read_sse_line_or_abort(
    client,
    guard_bound_ms(clock, progress_deadline),
    should_abort,
  ) catch {
    @async.TimeoutError =>
      return match guard_decide_timeout(clock) {
        Total => GuardTotalTimeout
        Idle => GuardIdleTimeout
      }
    err => raise err
  }
  match outcome {
    Ok(Some(line)) => GotLine(line)
    Ok(None) => StreamEof
    Err(_aborted) => GuardAborted
  }
}

///|
/// 等响应头（TTFT），受与读行相同的两道上限约束（#62 / #59）：网关收下
/// 请求却不回头（上游排队、挂起）时，回合循环不再无限等。中断照旧生效
/// （轮询在 `end_request_or_abort` 里，R8-m2）；transport 错误原样向上抛。
async fn end_request_guarded(
  client : @http.Client,
  clock : CallClock,
  should_abort : () -> Bool,
) -> HeadOutcome {
  let now = @async.now()
  match clock.total_deadline() {
    Some(deadline) => if now >= deadline { return HeadTotalTimeout }
    None => ()
  }
  if now >= clock.initial_progress_deadline() {
    return HeadIdleTimeout
  }
  let outcome = @async.with_timeout(
    guard_bound_ms(clock, clock.initial_progress_deadline()),
    async fn() { end_request_or_abort(client, should_abort) },
  ) catch {
    @async.TimeoutError =>
      return match guard_decide_timeout(clock) {
        Total => HeadTotalTimeout
        Idle => HeadIdleTimeout
      }
    err => raise err
  }
  match outcome {
    Ok(response) => GotHead(response)
    Err(_aborted) => HeadAborted
  }
}

///|
/// 等一行 SSE，同时轮询中断。
///
/// 只在分片边界查 `should_abort` 的话，provider 静默时（长思考、网关缓冲）
/// Esc 要等到空闲超时才生效。这里把「读一行」与「轮询中断」用 task group
/// 并起来：谁先完成谁 `return_immediately`（取消另一个并定下返回值），
/// 轮询每 100ms 查一次。读行被取消可能丢半行 SSE —— 只有在中断 / 超时
/// 时发生，那时那半行本来就是废弃数据，可接受。
async fn read_sse_line_or_abort(
  client : @http.Client,
  timeout_ms : Int32,
  should_abort : () -> Bool,
) -> Result[String?, Unit] {
  let winner : @ref.Ref[Bool] = @ref.Ref(false)
  let result : @ref.Ref[Result[String?, Unit]] = @ref.Ref(Err(()))
  @async.with_task_group() <| group => {
    group.spawn_bg(async fn() {
      // 读行：Ok(line) / Ok(None)（EOF）。超时错误从这里抛出。
      let v = Ok(read_sse_line(client, timeout_ms))
      if winner.val {
        return
      }
      winner.val = true
      result.val = v
      group.return_immediately(())
      return
    })
    group.spawn_bg(async fn() {
      // 中断轮询：查到就返回 Err（result 初始值）—— 中断时读行那半行是
      // 废弃数据。
      while !should_abort() {
        if winner.val {
          return
        }
        @async.sleep(100)
      }
      if winner.val {
        return
      }
      winner.val = true
      group.return_immediately(())
      return
    })
  }
  result.val
}

///|
/// 等响应头（写完请求体之后的 `end_request()`），同时轮询中断（R8-m2）。
///
/// 网关在首个 token 就绪时才回响应头，历史越大 TTFT 越长 —— 不纳入检查点
/// 的话，压缩中点「新会话」要干等完整 TTFT（真机实测 12–27s 基线缩到
/// 2.8s 后剩下的全是这段）。与 `read_sse_line_or_abort` 同一套 task group
/// 竞速：谁先完成谁 `return_immediately`，轮询每 100ms 查一次。
///
/// 返回 `Ok(response)`：头到了。`Err(())`：轮询查到中断 —— 连接就此废弃
/// （调用方的 `defer client.close()` 收尾，被取消的读任务丢掉的是中断
/// 场景下的废弃数据）。transport 错误从 `end_request()` 原样向上抛，
/// 调用方照旧报 transport error。
async fn end_request_or_abort(
  client : @http.Client,
  should_abort : () -> Bool,
) -> Result[@http.Response, Unit] {
  let winner : @ref.Ref[Bool] = @ref.Ref(false)
  let result : @ref.Ref[Result[@http.Response, Unit]] = @ref.Ref(Err(()))
  @async.with_task_group() <| group => {
    group.spawn_bg(async fn() {
      // 等响应头：transport 错误从这里向上传播。
      let response = client.end_request()
      if winner.val {
        return
      }
      winner.val = true
      result.val = Ok(response)
      group.return_immediately(())
      return
    })
    group.spawn_bg(async fn() {
      // 中断轮询：查到就返回 Err（result 初始值）。
      while !should_abort() {
        if winner.val {
          return
        }
        @async.sleep(100)
      }
      if winner.val {
        return
      }
      winner.val = true
      group.return_immediately(())
      return
    })
  }
  result.val
}

///|
/// 压缩被用户中断时的报错文案（CompactFailed 的 error 字段）。
fn compact_aborted_text() -> String {
  "压缩中止：用户中断（对话原样保留）"
}

///|
fn truncate(text : String, width : Int32) -> String {
  if text.length() <= width {
    text
  } else {
    text[:width].to_owned() + "…"
  }
}

///|
/// 接缝 ②：一次对话 / 摘要请求的 HTTP 头。
///
/// - openai：`Authorization: Bearer`（key 空不发，与既有行为字节一致）；
/// - anthropic：`x-api-key` + 钉死的 `anthropic-version`（pi / SDK 现行口径），
///   **不发** `Authorization`。
///
/// `extra` 是 models.json 模型级 `headers`，原样合并（同名覆盖默认头）。
fn request_headers(
  protocol : Protocol,
  api_key : String,
  extra : Map[String, String],
) -> @http.Headers {
  let headers : @http.Headers = Map([])
  headers["Content-Type"] = "application/json"
  headers["Accept"] = "text/event-stream"
  match protocol {
    OpenaiCompletions =>
      if !api_key.is_empty() {
        headers["Authorization"] = "Bearer " + api_key
      }
    AnthropicMessages => {
      headers["anthropic-version"] = "2023-06-01"
      if !api_key.is_empty() {
        headers["x-api-key"] = api_key
      }
    }
  }
  for key, value in extra {
    headers[key] = value
  }
  headers
}

///|
/// 接缝 ⑤：非 2xx → （报错文案，错误类别）。
///
/// openai 分支 = 现文案原样。anthropic 分支解 `{"error":{"type","message"}}`
/// 信封：`"http N: <type>: <message>"`（magpie 的 404 无 type → 只带
/// message；非 JSON 体 → 原文截断，与 openai 同）。**error.message 必须原样
/// 进文案**：`looks_like_context_overflow` 靠 "prompt is too long" 触发压缩。
/// error.type 细化可重试口径：overloaded / rate_limit 无论码都 Network。
fn http_failure(
  protocol : Protocol,
  code : Int32,
  body : String,
) -> (String, @common.LlmErrorKind) {
  match protocol {
    OpenaiCompletions => {
      let kind = classify_status(code, body)
      let text = "http " + code.to_string() + ": " + truncate(body, 400)
      (text, kind)
    }
    AnthropicMessages => {
      let mut etype : String? = None
      let mut message = ""
      let parsed = @json.parse(body) catch { _ => Json::null() }
      match parsed {
        Object(obj) =>
          match obj.get("error") {
            Some(Object(error)) => {
              match error.get("type") {
                Some(String(t)) => etype = Some(t)
                _ => ()
              }
              message = jstring(error.get("message")).unwrap_or("")
            }
            _ => ()
          }
        _ => ()
      }
      let text = match etype {
        Some(t) => "http " + code.to_string() + ": " + t + ": " + message
        None => {
          let rest = if message.is_empty() {
            truncate(body, 400)
          } else {
            message
          }
          "http " + code.to_string() + ": " + rest
        }
      }
      let kind = match etype {
        Some("overloaded_error") | Some("rate_limit_error") => @common.Network
        Some("timeout_error") => @common.Timeout
        _ => classify_status(code, body)
      }
      (text, kind)
    }
  }
}

///|
/// HTTP 状态码 → 错误类别。429 与 5xx 按可重试的网络错误处理（与 pi 的 retry 口径一致）。
/// 402（billing）→ Auth；408 → Timeout；413 → Model（anthropic 的 request too large）。
fn classify_status(code : Int32, body : String) -> @common.LlmErrorKind {
  if code == 401 || code == 403 || code == 402 {
    @common.Auth
  } else if code == 408 {
    @common.Timeout
  } else if code == 404 || code == 413 {
    @common.Model
  } else if code == 429 || code >= 500 {
    @common.Network
  } else if code == 400 || code == 422 {
    @common.Model
  } else if body.to_lower().contains("timeout") {
    @common.Timeout
  } else {
    @common.Unknown
  }
}

///|
fn classify_transport(message : String) -> @common.LlmErrorKind {
  let kind = @common.classify_llm_error(message)
  match kind {
    // 连接被掐断的文案千奇百怪；transport 层的失败默认按网络抖动处理。
    @common.Unknown => @common.Network
    _ => kind
  }
}

///|
/// 流中 error 事件的定性（N1）：没有 HTTP 状态码可比，OpenRouter 等网关
/// 又会原样透传上游文案（"Upstream request aborted" / "Model is overloaded"
/// 很常见），而 `classify_llm_error` 的关键字规则是为 transport 文案设计的
/// —— 含 abort / model / api key 字样的上游报错会被误判成
/// Aborted / Model / Auth（不可重试），Aborted 还会被当成用户主动中止展示。
/// 这里只认 Timeout（含 timeout / 超时），其余一律 Network（可重试）。
fn classify_upstream_error(message : String) -> @common.LlmErrorKind {
  if @common.classify_llm_error(message) == @common.Timeout {
    @common.Timeout
  } else {
    @common.Network
  }
}

///|
/// 解析 provider / model（每次请求都重新解析：`/model` 切过之后要立刻生效）。
async fn run_agent_effect(
  config : PiConfig,
  options : ChatOptions,
  hooks : ProviderHooks,
  state : @state.AgentState,
  dispatch : @runtime.Dispatch,
) -> Unit {
  let provider = if state.model.provider.is_empty() {
    None
  } else {
    Some(state.model.provider)
  }
  let model = if state.model.model_id.is_empty() {
    None
  } else {
    Some(state.model.model_id)
  }
  let resolved = config.resolve(
    provider?,
    model?,
    api_key?=options.api_key,
    thinking=state.model.thinking_level,
  ) catch {
    err => {
      dispatch.send(
        @action.LlmFailed({
          error: err.to_string(),
          kind: @common.Model,
          node_id: None,
          cause: None,
        }),
      )
      return
    }
  }
  stream_completion(resolved, state, options, hooks, dispatch)
}

///|
/// 外部工具（扩展注册的工具）的接入点。
///
/// provider 不认识扩展：它只拿到三个回调 ——「这个名字归你吗」「跑一下」
/// 「顺手发个事件」。具体怎么接（bun 宿主 / 行协议）是 `core/ext` 的事。
///
/// `emit` 对**内置工具也发**：pi 里 `tool_execution_start` / `tool_execution_end`
/// 覆盖所有工具，扩展靠它做审计、脱敏、提醒。
pub(all) struct ExternalTools {
  /// 这个工具名是不是外部的。
  owns : (String) -> Bool
  /// 真跑一次。失败应该折成 `is_error` 的结果，而不是上抛。
  run : async (@message.ToolCall) -> @tools.ToolOutcome
  /// 发一个工具事件（事件名 + JSON 文本载荷）。失败不掐回合。
  emit : async (String, String) -> Unit
}

///|
/// 远程工具（RemoteReActAgent）的接入点：与 `ExternalTools` 同形但**没有**
/// 事件钩子 —— `tool_execution_start / end` 对每个工具只发一次（走
/// `external` 那侧），远程执行位置不再发第二遍。具体怎么接（TCP 行协议）
/// 是 `core/rtools` 的事。
pub(all) struct RemoteExecutor {
  /// 这个工具名归远程宿主吗。
  owns : (String) -> Bool
  /// 真跑一次。失败折成 `is_error` 的结果，不上抛。
  run : async (@message.ToolCall) -> @tools.ToolOutcome
}

///|
/// 工具事件的载荷（字段名照 pi；内核没有的那些不编）。
fn tool_event_payload(
  kind : String,
  call : @message.ToolCall,
  outcome? : @tools.ToolOutcome,
) -> String {
  let fields : Map[String, Json] = Map([])
  fields["type"] = Json::string(kind)
  fields["toolCallId"] = Json::string(call.id)
  fields["toolName"] = Json::string(call.name)
  match outcome {
    None =>
      fields["args"] = @json.parse(call.arguments) catch {
        _ => Json::object(Map([]))
      }
    Some(outcome) => {
      let content : Array[Json] = []
      for block in outcome.content {
        match block {
          @message.Text(text) =>
            content.push(
              Json::object({
                "type": Json::string("text"),
                "text": Json::string(text),
              }),
            )
          _ => ()
        }
      }
      fields["content"] = Json::array(content)
      fields["isError"] = Json::boolean(outcome.is_error)
    }
  }
  Json::object(fields).stringify()
}

///|
/// 名册条目：路由链里「扩展 / 远程」两个进程外执行位置的统一形状。
/// （本地不是名册 —— 它有 env / 进度语义，走 `@tools.execute`。）
struct RouteTarget {
  owns : (String) -> Bool
  run : async (@message.ToolCall) -> @tools.ToolOutcome
}

///|
/// 工具批次的执行：**路由链**「扩展名册 → 远程名册 → 本地执行」。
///
/// 三个执行位置共用这一条 effect，互不知晓 —— 名册只拿到「名字归不归我」
/// 与「跑一下」，中断 / 进度 / ToolStart / ToolResult 的语义因此对三者一致。
/// 启用检查的口径也一致：`state.prompt.tools` 是**真正声明给模型**的那份，
/// 没声明的名字无论落在哪个名册上，硬调都只回「未知工具」（与 pi 的
/// `getTool()` 同口径）。
///
/// `external?` 是扩展注册的工具；`remote?` 是远程工具宿主（RemoteReActAgent）
/// 的注册表 —— 远程只接管它声明过的名字，其余照旧走本地 `@tools.execute`。
pub async fn run_tools_with_hooks(
  state : @state.AgentState,
  calls : Array[@message.ToolCall],
  dispatch : @runtime.Dispatch,
  hooks : ProviderHooks,
  external? : ExternalTools,
  remote? : RemoteExecutor,
  shell_default_timeout_seconds~ : Int32 = @tools.default_shell_timeout_seconds,
) -> Unit {
  let enabled : Array[String] = []
  for definition in state.prompt.tools {
    enabled.push(definition.name)
  }
  let mut index = 0
  while index < calls.length() {
    (hooks.on_tick)(dispatch)
    // 工具批次里的中断点：正在跑的那一条**不打断**（进程已经起来了，硬停会留下
    // 半截文件），从下一条起补失败结果再收工 —— 每个 toolCall 都必须有结果，
    // 否则下一轮请求就是非法消息序列。
    if (hooks.should_abort)() {
      while index < calls.length() {
        let skipped = calls[index]
        dispatch.send(
          @action.ToolResult({
            tool_call_id: skipped.id,
            tool_name: skipped.name,
            content: [@message.Text("用户中断，未执行")],
            is_error: true,
            timestamp: @sys.now(),
          }),
        )
        index = index + 1
      }
      dispatch.send(abort_failure())
      return
    }
    let call = calls[index]
    dispatch.send(@action.ToolStart(call))
    let env : Map[String, String] = Map([])
    if !state.session_id.is_empty() {
      env["PI_SESSION_ID"] = state.session_id
    }
    if !state.model.provider.is_empty() {
      env["PI_PROVIDER"] = state.model.provider
    }
    if !state.model.model_id.is_empty() {
      env["PI_MODEL"] = state.model.model_id
    }
    if !state.model.thinking_level.is_empty() {
      env["PI_REASONING_LEVEL"] = state.model.thinking_level
    }
    // 自身会话的事实来源文件（会话 JSONL）。模型在 bash 里用它对自己做
    // `pi-moon session get` / `pi-moon session patch`（append-only 投影）。
    if !state.session_path.is_empty() {
      env["PI_MOON_SESSION"] = state.session_path
      env["PI_MOON_SESSION_ID"] = state.session_id
    }
    // 扩展的事件钩子：开始那头必须在工具真的跑之前（钩子可能想记下将要发生的事）。
    match external {
      Some(runner) =>
        (runner.emit)(
          "tool_execution_start",
          tool_event_payload("tool_execution_start", call),
        )
      None => ()
    }
    // 路由链：按名册顺序找第一个认领这个名字的执行位置；谁都不认领就本地执行。
    let targets : Array[RouteTarget] = []
    match external {
      Some(runner) => targets.push({ owns: runner.owns, run: runner.run, })
      None => ()
    }
    match remote {
      Some(remote) => targets.push({ owns: remote.owns, run: remote.run, })
      None => ()
    }
    let mut owner : RouteTarget? = None
    for target in targets {
      if (target.owns)(call.name) {
        owner = Some(target)
        break
      }
    }
    let outcome : @tools.ToolOutcome = match owner {
      Some(target) =>
        // 启用口径对所有执行位置一致：没声明给模型的硬调只得「未知工具」。
        if enabled.contains(call.name) {
          (target.run)(call)
        } else {
          {
            content: [@message.Text("未知工具：" + call.name)],
            is_error: true,
          }
        }
      None =>
        @tools.execute(
          state.cwd,
          call,
          env~,
          enabled~,
          should_abort=hooks.should_abort,
          on_progress=async fn(blocks) {
            (hooks.on_tool_progress)(call.name, blocks)
            dispatch.send(
              @action.ToolProgress({ tool_call_id: call.id, content: blocks, }),
            )
          },
          default_timeout_seconds=shell_default_timeout_seconds,
        )
    }
    match external {
      Some(runner) =>
        (runner.emit)(
          "tool_execution_end",
          tool_event_payload("tool_execution_end", call, outcome~),
        )
      None => ()
    }
    dispatch.send(
      @action.ToolResult({
        tool_call_id: call.id,
        tool_name: call.name,
        content: outcome.content,
        is_error: outcome.is_error,
        timestamp: @sys.now(),
      }),
    )
    index = index + 1
    // **正在跑的那一条被中断收掉**（should_abort 在执行期间变真）：杀进程的
    // 那条结果已经发出（带「用户中断」），从这里起剩余的补失败结果再收工 ——
    // 每个 toolCall 都必须有结果，收工方式与「批次间中断」同一套。
    if (hooks.should_abort)() {
      while index < calls.length() {
        let skipped = calls[index]
        dispatch.send(
          @action.ToolResult({
            tool_call_id: skipped.id,
            tool_name: skipped.name,
            content: [@message.Text("用户中断，未执行")],
            is_error: true,
            timestamp: @sys.now(),
          }),
        )
        index = index + 1
      }
      dispatch.send(abort_failure())
      return
    }
  }
  dispatch.send(@action.ToolBatchDone(calls.length()))
}

///|
async fn run_tools_default(
  state : @state.AgentState,
  calls : Array[@message.ToolCall],
  dispatch : @runtime.Dispatch,
) -> Unit {
  run_tools_with_hooks(state, calls, dispatch, noop_hooks())
}

///|
priv struct SummaryResult {
  text : String
  usage : @message.Usage?
}

///|
/// 组一个摘要预算：`ratio` 是 reserve 的百分比，再按模型的 max_tokens 封顶。
fn summary_budget(
  reserve_tokens : Int32,
  model_max : Int32?,
  ratio : Int32,
) -> Int32 {
  let raw = reserve_tokens * ratio / 100
  let capped = match model_max {
    Some(max) => if max > 0 && max < raw { max } else { raw }
    None => raw
  }
  if capped < 1 {
    1
  } else {
    capped
  }
}

///|
fn part_text(part : @message.AssistantPart) -> String {
  let builder = StringBuilder()
  for block in part.content {
    match block {
      @message.Text(text) => builder.write_string(text)
      _ => ()
    }
  }
  builder.to_string().trim().to_owned()
}

///|
/// 打一次摘要请求（流式收完，但不往环上发 delta）。
///
/// 失败用 `Err` 返回而不是 dispatch：调用方要先把两次摘要（历史 + 半轮前缀）
/// 都拿到才 dispatch 一条 `compact.done`。
/// 一次摘要调用。`should_abort` 在「等响应头」与 SSE 行边界轮询（R7-m5；
/// 响应头段是 R8-m2 外扩的检查点）：压缩不再无视中断 —— 轮询查到就放弃
/// 本次调用，历史原样保留。
async fn summarization_call(
  resolved : ResolvedProvider,
  system_prompt : String,
  user_text : String,
  options : ChatOptions,
  max_tokens : Int32,
  should_abort : () -> Bool,
) -> Result[SummaryResult, String] {
  let message : @message.Message = @message.UserMsg({
    content: [@message.Text(user_text)],
    timestamp: @sys.now(),
    compaction_summary: false,
    tokens_before: 0,
  })
  let body = build_summary_request_body(
    resolved,
    system_prompt,
    [message],
    max_tokens,
  ).stringify()
  let clock : CallClock = {
    started_at: @async.now(),
    idle_ms: options.idle_timeout_ms,
    total_ms: options.max_call_time_ms,
  }
  let url = resolved.protocol.url(resolved.base_url)
  let headers = request_headers(resolved.protocol, resolved.api_key, resolved.model.headers)
  let client = @http.post_stream(url, headers~) catch {
    err =>
      return Err(
        llm_error_context(resolved, clock.started_at) +
        "transport error: " +
        err.to_string(),
      )
  }
  defer client.close()
  let response = try {
    client.write(body)
    // 等响应头也在检查点内（R8-m2；#62 起再加超时守卫）：网关在首个 token
    // 就绪时才回头，历史越大 TTFT 越长 —— 不纳入的话压缩中点「新会话」
    // 要干等完整 TTFT；网关不回头时也不再无限等。
    match end_request_guarded(client, clock, should_abort) {
      GotHead(response) => response
      HeadAborted => return Err("用户中断了压缩")
      HeadIdleTimeout =>
        return Err(
          llm_timeout_error(
            resolved,
            clock,
            kind="响应头超时（TTFT）：\{fmt_seconds(clock.idle_ms)}s 内未收到响应头",
            hint=hint_ttft(),
          ),
        )
      HeadTotalTimeout =>
        return Err(
          llm_timeout_error(
            resolved,
            clock,
            kind="总时长超限：--max-call-time \{fmt_seconds(clock.total_ms)}s 已到（真实增量持续到达也会被硬顶；按每次尝试计）",
            hint=hint_total(),
          ),
        )
    }
  } catch {
    err =>
      return Err(
        llm_error_context(resolved, clock.started_at) +
        "transport error: " +
        err.to_string(),
      )
  }
  if response.code < 200 || response.code >= 300 {
    // 错误体读取也套上限（评审 m5）；#59 上下文（M5）。
    let text = @async.with_timeout(
      clock.idle_ms,
      async fn() { client.read_all().text() },
    ) catch { _ => "" }
    let (failure, _kind) = http_failure(resolved.protocol, response.code, text)
    return Err(llm_error_context(resolved, clock.started_at) + failure)
  }
  let accumulator = StreamAccumulator::new()
  let mut progress_deadline = clock.initial_progress_deadline()
  while !accumulator.done {
    let outcome = read_line_guarded(
      client, clock, progress_deadline, should_abort,
    ) catch {
      err =>
        return Err(
          llm_error_context(resolved, clock.started_at) +
          "stream error: " +
          err.to_string(),
        )
    }
    let line = match outcome {
      GotLine(line) => line
      StreamEof => break
      // 中断：放弃半截摘要（半截摘要本就不许进 messages）。
      GuardAborted => return Err("用户中断了压缩")
      GuardIdleTimeout =>
        return Err(
          llm_timeout_error(
            resolved,
            clock,
            kind="空闲超时：\{fmt_seconds(clock.idle_ms)}s 内没有任何模型事件（心跳/空行/空包不续命）",
            hint=hint_idle(),
          ),
        )
      GuardTotalTimeout =>
        return Err(
          llm_timeout_error(
            resolved,
            clock,
            kind="总时长超限：--max-call-time \{fmt_seconds(clock.total_ms)}s 已到（真实增量持续到达也会被硬顶；按每次尝试计）",
            hint=hint_total(),
          ),
        )
    }
    // 与主调用同一套口径：只有模型事件给 idle 截止点续命（#62）；
    // 流中 error 同样立即收工（评审 m8）。
    let outcome = accumulator.apply_protocol_line(resolved.protocol, line)
    match outcome.upstream_error {
      Some(message) =>
        return Err(
          llm_error_context(resolved, clock.started_at) +
          "上游流中报错：" +
          message,
        )
      None => ()
    }
    // 流中失败（anthropic 的 `error` 事件，走 DeltaError）：半截摘要绝不
    // 进 messages —— 不接这条臂的话，有 text 的半截会被当成成功摘要。
    match outcome.delta {
      DeltaError(text, _) =>
        return Err(llm_error_context(resolved, clock.started_at) + text)
      _ => ()
    }
    if outcome.progress {
      progress_deadline = @async.now() + clock.idle_ms.to_int64()
    }
  }
  if accumulator.is_truncated() {
    return Err(
      llm_error_context(resolved, clock.started_at) +
      truncation_error(resolved.protocol),
    )
  }
  let part = accumulator.to_assistant_part(resolved.model)
  // 半截摘要绝对不能进 messages：模型会拿着残缺的「进度」继续干，
  // 比不压糟糕得多。pi 的 `getSummarizationFailure` 专门拦这一条。
  if part.stop_reason == "length" {
    return Err("generation hit the token cap and the summary is incomplete")
  }
  if !part.tool_calls().is_empty() {
    return Err("summarization attempted to call a tool")
  }
  let text = part_text(part)
  if text.is_empty() {
    return Err("summary was empty")
  }
  Ok({ text, usage: part.usage, })
}

///|
fn merge_unique(target : Array[String], extra : Array[String]) -> Unit {
  for item in extra {
    if !target.contains(item) {
      target.push(item)
    }
  }
}

///|
/// 压缩的真正干活处：读 `state.compact_plan` → 生成摘要 → dispatch `compact.done`。
///
/// effect 不改 state（本项目的不变式）：它只发 action，换历史是迁移的事。
async fn run_compact_effect(
  config : PiConfig,
  options : ChatOptions,
  should_abort : () -> Bool,
  state : @state.AgentState,
  dispatch : @runtime.Dispatch,
) -> Unit {
  // 中断在压缩里同样生效（R7-m5）：run_compact 之前从不读 should_abort，
  // 压缩中点「新会话」/按停止只能干等 1-2 次 LLM 调用结束。入口先查一次，
  // 连接/写请求/等响应头由 end_request_or_abort 的轮询查（R8-m2），响应头
  // 之后由 summarization_call 的行边界轮询查。
  if should_abort() {
    dispatch.send(@action.CompactFailed({ error: compact_aborted_text(), }))
    return
  }
  let plan = match state.compact_plan {
    Some(plan) => plan
    None => {
      // 正常情况下接线已经用 `compact.done` 处理了「没什么可压」，走到这里
      // 说明状态不对 —— 回一条空结果，别让 compacting 卡死。
      dispatch.send(
        @action.CompactDone({
          messages: state.messages,
          summary: "",
          tokens_before: 0,
          summarized_count: 0,
          kept_count: state.messages.length(),
          usage: None,
        }),
      )
      return
    }
  }
  let provider = if state.model.provider.is_empty() {
    None
  } else {
    Some(state.model.provider)
  }
  let model = if state.model.model_id.is_empty() {
    None
  } else {
    Some(state.model.model_id)
  }
  let resolved = config.resolve(
    provider?,
    model?,
    api_key?=options.api_key,
    thinking=state.model.thinking_level,
  ) catch {
    err => {
      dispatch.send(@action.CompactFailed({ error: err.to_string(), }))
      return
    }
  }
  // 摘要调用的失败出口：中断与失败分开措辞（R7-m5）—— 中止不是故障，
  // 树上的 error 节点要如实反映「是谁停的」；两者历史都原样保留。
  let fail = fn(error : String) -> Unit raise {
    let text = if should_abort() {
      compact_aborted_text()
    } else {
      "上下文压缩失败（对话原样保留）：" + error
    }
    dispatch.send(@action.CompactFailed({ error: text, }))
  }
  // 窗口小的模型要夹紧 reserve / keepRecent（理由见 `effective_settings`）。
  let settings = @compact.effective_settings(
    state.compact_settings,
    state.model.context_window,
  )
  let history_budget = summary_budget(
    settings.reserve_tokens,
    resolved.model.max_tokens,
    80,
  )
  let previous = @compact.last_summary_text(plan.summarized)
  let history = summarization_call(
    resolved,
    @compact.summarization_system_prompt(),
    @compact.summarize_prompt(plan.summarized, previous),
    options,
    history_budget,
    should_abort,
  )
  let history_result = match history {
    Ok(result) => result
    Err(error) => {
      fail(error)
      return
    }
  }
  let mut summary = history_result.text
  let mut usage = history_result.usage
  // 切点落在一轮中间：前半轮另做一段摘要并拼在后面（pi 的合并形状）。
  if plan.is_split_turn && !plan.turn_prefix.is_empty() {
    let prefix_budget = summary_budget(
      settings.reserve_tokens,
      resolved.model.max_tokens,
      50,
    )
    let prefix = summarization_call(
      resolved,
      @compact.summarization_system_prompt(),
      @compact.turn_prefix_prompt(plan.turn_prefix),
      options,
      prefix_budget,
      should_abort,
    )
    match prefix {
      Ok(result) => {
        summary = summary +
          "\n\n---\n\n**Turn Context (split turn):**\n\n" +
          result.text
        usage = match (usage, result.usage) {
          (Some(a), Some(b)) => Some(@message.add_usage(a, b))
          (Some(a), None) => Some(a)
          (None, Some(b)) => Some(b)
          (None, None) => None
        }
      }
      Err(error) => {
        fail(error)
        return
      }
    }
  }
  // 文件清单附在摘要末尾：压缩之后模型仍要知道这个会话碰过什么文件。
  let (read, modified) = @compact.file_lists(plan.summarized)
  let (prefix_read, prefix_modified) = @compact.file_lists(plan.turn_prefix)
  let read_all : Array[String] = []
  let modified_all : Array[String] = []
  merge_unique(read_all, read)
  merge_unique(read_all, prefix_read)
  merge_unique(modified_all, modified)
  merge_unique(modified_all, prefix_modified)
  summary = summary + @compact.format_file_operations(read_all, modified_all)
  let summary_message = @compact.build_summary_message(
    summary,
    plan.tokens_before,
    @sys.now(),
  )
  let messages : Array[@message.Message] = [summary_message]
  for message in plan.kept {
    messages.push(message)
  }
  dispatch.send(
    @action.CompactDone({
      messages,
      summary,
      tokens_before: plan.tokens_before,
      summarized_count: plan.summarized.length(),
      kept_count: plan.kept.length(),
      usage,
    }),
  )
}

///|
/// 用 pi 配置驱动的 effect 表。
pub fn effect_table(
  config : PiConfig,
  options : ChatOptions,
) -> @runtime.EffectTable {
  effect_table_full(config, options, noop_hooks(), run_tools_default)
}

///|
/// 带上渲染钩子（CLI / 界面用）。
///
/// `external?` 把扩展注册的工具接进来，`remote?` 把远程工具宿主的注册表接
/// 进来：三者（扩展 / 远程 / 本地）走同一条 effect，于是中断、进度、
/// ToolStart/ToolResult 的语义对三者一致。
pub fn effect_table_with_hooks(
  config : PiConfig,
  options : ChatOptions,
  hooks : ProviderHooks,
  external? : ExternalTools,
  remote? : RemoteExecutor,
) -> @runtime.EffectTable {
  effect_table_full(config, options, hooks, async fn(state, calls, dispatch) {
    run_tools_with_hooks(
      state,
      calls,
      dispatch,
      hooks,
      external?,
      remote?,
      shell_default_timeout_seconds=config.shell.default_timeout_seconds,
    )
  })
}

///|
/// 工具执行由调用方注入。
pub fn effect_table_with_tools(
  config : PiConfig,
  options : ChatOptions,
  run_tools : async (
    @state.AgentState,
    Array[@message.ToolCall],
    @runtime.Dispatch,
  ) -> Unit,
) -> @runtime.EffectTable {
  effect_table_full(config, options, noop_hooks(), run_tools)
}

///|
/// 全部可注入：钩子管渲染，run_tools 管工具。
pub fn effect_table_full(
  config : PiConfig,
  options : ChatOptions,
  hooks : ProviderHooks,
  run_tools : async (
    @state.AgentState,
    Array[@message.ToolCall],
    @runtime.Dispatch,
  ) -> Unit,
) -> @runtime.EffectTable {
  {
    run_agent: async fn(state, dispatch) {
      run_agent_effect(config, options, hooks, state, dispatch)
    },
    run_tools,
    run_compact: async fn(state, dispatch) {
      run_compact_effect(config, options, hooks.should_abort, state, dispatch)
    },
  }
}

///|
/// `--list-models` 用：把配置里有什么原样列出来（不打网络、不打印 key）。
pub fn PiConfig::describe_models(self : PiConfig) -> String {
  let lines : Array[String] = []
  if self.providers.is_empty() {
    lines.push(
      "（models.json 里没有 provider；可用内置：" +
      "openai / anthropic / deepseek / openrouter / groq / mistral / xai / together / " +
      "moonshot / zhipu / dashscope / ollama）",
    )
  }
  for provider in self.providers {
    let key = if provider.api_key is Some(_) {
      "key in models.json"
    } else if self.auth.contains(provider.name) {
      "key in auth.json"
    } else if self.env.contains(provider_env_key(provider.name)) {
      "key in env"
    } else {
      "no key"
    }
    lines.push(
      provider.name +
      "  " +
      provider.base_url +
      "  [" +
      key +
      "]  api=" +
      provider.api,
    )
    for model in provider.models {
      lines.push(
        "  - " +
        model.id +
        "  (" +
        model.name +
        ")" +
        (if model.reasoning { "  reasoning" } else { "" }) +
        (if model.context_window > 0 {
          "  ctx=" + model.context_window.to_string()
        } else {
          ""
        }) +
        // 模型级 api 与 provider 不同时才标（多协议网关的常见形状）。
        (if model.api != provider.api {
          "  api=" + model.api
        } else {
          ""
        }),
      )
    }
  }
  if self.default_provider is Some(_) || self.default_model is Some(_) {
    lines.push(
      "default: " +
      self.default_provider.unwrap_or("-") +
      "/" +
      self.default_model.unwrap_or("-") +
      " thinking=" +
      self.default_thinking_level,
    )
  }
  lines.join("\n")
}
