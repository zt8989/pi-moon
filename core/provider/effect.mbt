// 真实 provider 的 effect 表：用 faceoff 的线协议 + moonbitlang/async 的 HTTP 客户端。
//
// 分工：
//   - `Settings` 负责 baseUrl → /chat/completions 的拼接与凭证字段；
//   - `parse_sse_line` 负责 SSE 协议（文本 / 思考 / usage / finish / done）；
//   - 本文件补上 agent 需要的两样：**messages 历史**（`request.mbt`）与
//     **delta.tool_calls**（`sse.mbt`）；
//   - 传输走 `@http.post_stream`，每一行读取套一个空闲超时。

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
    on_tick: async fn(_) { () },
  }
}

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
  let body = build_request_body(resolved, state, options, true).stringify()
  let settings = resolved.endpoint_settings(state.prompt.system_prompt)
  let url = settings.chat_completions_url()
  let headers : @http.Headers = Map([])
  headers["Content-Type"] = "application/json"
  headers["Accept"] = "text/event-stream"
  if !resolved.api_key.is_empty() {
    headers["Authorization"] = "Bearer " + resolved.api_key
  }
  let client = @http.post_stream(url, headers~) catch {
    err => {
      dispatch.send(
        @action.LlmFailed({
          error: "transport error: " + err.to_string(),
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
    client.end_request()
  } catch {
    err => {
      dispatch.send(
        @action.LlmFailed({
          error: "transport error: " + err.to_string(),
          kind: @common.Network,
          node_id: None,
          cause: None,
        }),
      )
      return
    }
  }
  if response.code < 200 || response.code >= 300 {
    // 错误体也要按 UTF-8 解码（不要用 raw bytes 强转）。
    let text = client.read_all().text() catch { _ => "" }
    let kind = classify_status(response.code, text)
    dispatch.send(
      @action.LlmFailed({
        error: "http " + response.code.to_string() + ": " + truncate(text, 400),
        kind,
        node_id: None,
        cause: None,
      }),
    )
    return
  }
  let accumulator = StreamAccumulator::new()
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
    let outcome = read_sse_line_or_abort(
      client,
      options.idle_timeout_ms,
      hooks.should_abort,
    ) catch {
      @async.TimeoutError => {
        dispatch.send(
          @action.LlmFailed({
            error: "llm idle timeout after " +
            options.idle_timeout_ms.to_string() +
            "ms",
            kind: @common.Timeout,
            node_id: None,
            cause: Some(@common.CauseTimeout),
          }),
        )
        return
      }
      err => {
        let message = err.to_string()
        dispatch.send(
          @action.LlmFailed({
            error: "stream error: " + message,
            kind: classify_transport(message),
            node_id: None,
            cause: None,
          }),
        )
        return
      }
    }
    let line = match outcome {
      Err(_abort) => {
        // 轮询查到中断：与分片边界同一套收工 —— 半截回复保留，一个字都没
        // 收到才报 aborted 失败。
        match aborted_part(accumulator, resolved.model) {
          Some(part) =>
            dispatch.send(@action.LlmDone({ message: part, node_id: None, }))
          None => dispatch.send(abort_failure())
        }
        return
      }
      Ok(line) => line
    }
    let line = match line {
      Some(line) => line
      None => break
    }
    match accumulator.apply_line(line) {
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
        error: "stream ended before finish/[DONE]",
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
/// HTTP 状态码 → 错误类别。429 与 5xx 按可重试的网络错误处理（与 pi 的 retry 口径一致）。
fn classify_status(code : Int32, body : String) -> @common.LlmErrorKind {
  if code == 401 || code == 403 {
    @common.Auth
  } else if code == 404 {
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
      Some(runner) => targets.push({ owns: runner.owns, run: runner.run })
      None => ()
    }
    match remote {
      Some(remote) => targets.push({ owns: remote.owns, run: remote.run })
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
  let settings = resolved.endpoint_settings(system_prompt)
  let url = settings.chat_completions_url()
  let headers : @http.Headers = Map([])
  headers["Content-Type"] = "application/json"
  headers["Accept"] = "text/event-stream"
  if !resolved.api_key.is_empty() {
    headers["Authorization"] = "Bearer " + resolved.api_key
  }
  let client = @http.post_stream(url, headers~) catch {
    err => return Err("transport error: " + err.to_string())
  }
  defer client.close()
  let response = try {
    client.write(body)
    // 等响应头也在检查点内（R8-m2）：网关在首个 token 就绪时才回头，历史
    // 越大 TTFT 越长 —— 不纳入的话压缩中点「新会话」要干等完整 TTFT。
    match end_request_or_abort(client, should_abort) {
      Ok(response) => response
      Err(_) => return Err("用户中断了压缩")
    }
  } catch {
    err => return Err("transport error: " + err.to_string())
  }
  if response.code < 200 || response.code >= 300 {
    let text = client.read_all().text() catch { _ => "" }
    return Err("http " + response.code.to_string() + ": " + truncate(text, 400))
  }
  let accumulator = StreamAccumulator::new()
  while !accumulator.done {
    let outcome = read_sse_line_or_abort(
      client,
      options.idle_timeout_ms,
      should_abort,
    ) catch {
      @async.TimeoutError =>
        return Err(
          "summary idle timeout after " +
          options.idle_timeout_ms.to_string() +
          "ms",
        )
      err => return Err("stream error: " + err.to_string())
    }
    // 中断：放弃半截摘要（半截摘要本就不许进 messages）。
    let line = match outcome {
      Err(_abort) => return Err("用户中断了压缩")
      Ok(line) => line
    }
    let line = match line {
      Some(line) => line
      None => break
    }
    let _ = accumulator.apply_line(line)
  }
  if accumulator.is_truncated() {
    return Err("stream ended before finish/[DONE]")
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
fn combine_usage(
  left : @message.Usage?,
  right : @message.Usage?,
) -> @message.Usage? {
  match (left, right) {
    (Some(a), Some(b)) =>
      Some({
        input_tokens: a.input_tokens + b.input_tokens,
        output_tokens: a.output_tokens + b.output_tokens,
        total_tokens: a.total_tokens + b.total_tokens,
        cost_total: a.cost_total + b.cost_total,
      })
    (Some(a), None) => Some(a)
    (None, Some(b)) => Some(b)
    (None, None) => None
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
    dispatch.send(
      @action.CompactFailed({ error: compact_aborted_text(), }),
    )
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
        usage = combine_usage(usage, result.usage)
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
    run_tools_with_hooks(state, calls, dispatch, hooks, external?, remote?)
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
      "openai / deepseek / openrouter / groq / mistral / xai / together / " +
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
