// 一切皆 Action。
//
// Agent 不是一等公民：它只是 `AgentRun` 这一个 action，和 `ToolCall`、
// `UserMessage`、`LlmDone` 完全平级。reducer 里没有任何 `if kind == 'agent'`
// 这类分支 —— 谁来执行 `AgentRun`（自己调 provider，还是别的什么东西）
// 是**接线**的事，由运行时注入的 effect 表决定。
//
// 环（用 action 名写出来就是全部）：
//
//   UserMessage → AgentRun → LlmStarted → LlmDelta* → LlmDone
//                                              ├─ 无工具 ────────────────→ (idle)
//                                              └─ 有工具 → ToolCall → ToolStart*
//                                                 → ToolResult* → ToolBatchDone → AgentRun
//
// 失败与重试也写在环里：
//
//   LlmFailed（可重试且还有次数）→ 相位仍 thinking → AgentRun（同一个 step 容器内重试）

///|
/// 工具的完整定义 —— 落进 state 后回放不必重跑。
///
/// 只留三样：真正进 LLM 请求的就是这三样。`parameters` 是 JSON schema 文本，
/// 原样透传给 provider。
pub(all) struct PromptToolDefinition {
  name : String
  description : String
  parameters : String
} derive(Eq, Debug)

///|
/// 模型能力（pi-ai `Model` 上那几个 supports* 标志）。
///
/// 只收三个**真正影响本项目行为**的：能不能中途插 system/developer、
/// 能不能中途加工具、支不支持 developer role。
pub(all) struct ModelCapabilities {
  mid_convo_system_messages : Bool
  mid_convo_tool_additions : Bool
  developer_role : Bool
} derive(Eq, Debug)

///|
pub let no_capabilities : ModelCapabilities = {
  mid_convo_system_messages: false,
  mid_convo_tool_additions: false,
  developer_role: false,
}

///|
/// 模型侧一整套参数 —— `ModelInit` 与 `ModelChanged` **共用同一形状**。
///
/// 两条 action 的差别只剩**语义**（装载 vs 切换），不再有「一条只带标识、
/// 另一条才带能力」的分裂。
pub(all) struct ModelSpec {
  provider : String
  model_id : String
  thinking_level : String
  reasoning : Bool
  capabilities : ModelCapabilities
  context_window : Int32
} derive(Eq, Debug)

///|
/// 装载 prompt：已经拼好的那一整段 system prompt + 工具的完整定义。
pub(all) struct PromptInitData {
  system_prompt : String
  tools : Array[PromptToolDefinition]
} derive(Eq, Debug)

///|
/// 用户说了什么。带附件时 `content` 是 text / image 块的混合。
pub(all) struct UserInput {
  text : String
  content : Array[@message.Content]
} derive(Eq, Debug)

///|
/// 排队输入（steer / followUp）。两条队列只差**投递时机**。
pub(all) struct QueuedInputAction {
  text : String
  content : Array[@message.Content]
  kind : @common.QueueKind
} derive(Eq, Debug)

///|
/// 关一步（step）的载荷。
///
/// **不带** `step_index` 之外的派生数字：`attempt` 由 reducer 自己从 state 算，
/// 写在这里等于多一份真相。
pub(all) struct StepEndData {
  step_index : Int32
  status : @trace.TraceNodeStatus
  tool_calls : Int32
} derive(Eq, Debug)

///|
/// 一次 LLM 调用完成。
pub(all) struct LlmDoneData {
  message : @message.AssistantPart
  /// 这次尝试对应的轨迹节点 id（effect 若知道就带上）。
  node_id : String?
} derive(Eq, Debug)

///|
/// LLM 调用失败。`kind` 决定要不要重试；`cause` 是给界面的具体原因。
pub(all) struct LlmFailedData {
  error : String
  kind : @common.LlmErrorKind
  node_id : String?
  cause : @common.StopCause?
} derive(Eq, Debug)

///|
/// 工具执行中的流式增量。
///
/// `content` 是「到目前为止的**全部**输出」，不是 diff —— 界面直接整个替换。
/// 终值由 `ToolResult` 写进 messages，这条只是给界面看的中间态。
pub(all) struct ToolProgressData {
  tool_call_id : String
  content : Array[@message.Content]
} derive(Eq, Debug)

///|
/// 恢复一个已落盘的会话：prompt / model 装载 + 消息 + 轨迹 + 落盘游标，
/// **一次性**写进 state。
///
/// 为什么不拆成 `prompt.init` + 一条条 `user.message`：那样会在轨迹树上重放
/// 一遍历史（节点重复、tip 错位），而且 `begin_trace` 会把装载节点补到错误的位置。
pub(all) struct SessionRestoredData {
  /// system prompt + **装载时**那一批工具（head）。
  prompt : PromptInitData
  /// **当前**工具集（中途 `tools.changed` 过的话与 `prompt.tools` 不同）。
  tools : Array[PromptToolDefinition]
  model : ModelSpec
  messages : Array[@message.Message]
  trace : @trace.TraceTree
  persisted_seq : Int32
  /// 会话文件里全部 LLM 调用的累计（回放算出；web 预算回收用活 state 快照）。
  /// SessionRestored 用它填 `session_usage`。
  usage : @message.Usage
} derive(Eq, Debug)

///|
/// 清空对话（可选换一个新会话 id）。
pub(all) struct ConversationResetData {
  session_id : String?
  /// 新会话的会话文件路径；None = 沿用旧路径。
  /// Web UI「＋ 新会话」必须给：复用旧路径会把旧对话泄漏进新会话、
  /// 文件里出现双 header，且 PI_MOON_SESSION 仍指向旧文件。
  session_path : String?
} derive(Eq, Debug)

///|
/// 压完了：`messages` 是**整份新历史**（摘要 + 保留的尾巴），不是增量 ——
/// 压缩的本质就是「替换中间一大段」，增量表达不了。
pub(all) struct CompactDoneData {
  messages : Array[@message.Message]
  /// 摘要正文（界面 / 轨迹上可展开看）。
  summary : String
  /// 压缩前的估算 token 数。
  tokens_before : Int32
  /// 被摘掉 / 保留的消息条数。`summarized_count == 0` 表示没有可压的内容。
  summarized_count : Int32
  kept_count : Int32
  /// 摘要这一次花掉的 token。
  usage : @message.Usage?
} derive(Eq, Debug)

///|
/// 压失败。**对话原样保留**（压缩是优化，不是正确性要求）。
pub(all) struct CompactFailedData {
  error : String
} derive(Eq, Debug)

///|
pub(all) enum AgentAction {
  PromptInit(PromptInitData)
  ModelInit(ModelSpec)
  ModelChanged(ModelSpec)
  ThinkingChanged(String)
  /// 人说了什么。相位不是 idle 时被忽略（不排队）。
  UserMessage(UserInput)
  /// 运行中的人输入：空闲时直接转成 UserMessage，否则入队。
  QueueInput(QueuedInputAction)
  /// 一条排队的输入已被取出并组装成 user 消息。
  QueueDelivered(QueuedInputAction)
  /// 清空两条队列（不再投递）。每条排队输入落一个 Aborted 轨迹节点
  /// （全文进 detail），不进 messages —— 清掉的输入留痕但不发给模型。
  QueueClear
  /// 一次用户输入引发的整个回合。
  TurnStart
  TurnEnd
  /// 续跑当前回合（`/continue`）：不插 user 消息，直接开一个新回合。
  TurnContinue
  /// 用户请求中断（Esc / Ctrl+C）。
  ///
  /// 这是**内核可见**的取消事件：effect 侧的 `should_abort` 闭包负责真的掐断
  /// 网络 / 杀进程，而这条 action 让 reducer 也知道「用户按了停」—— 于是
  /// `tool.batch.done` 在 aborted 时直接收回合，而不是再起一步 LLM 调用。
  /// 没有它的话，「工具批次正常跑完 + 用户已经按了 Esc」只能靠 effect 侧
  /// 再发一条 llm.failed 才能停下来，内核对取消全程失明。
  AbortRequest
  /// 一次 LLM 调用 + 它触发的工具批次。
  StepStart
  StepEnd(StepEndData)
  /// 跑一轮对话（= 调一次 LLM）。谁执行由 effect 表决定。
  AgentRun(String?)
  LlmStarted
  LlmDelta(String)
  LlmThinking(String)
  LlmDone(LlmDoneData)
  LlmFailed(LlmFailedData)
  /// 重试用尽或不该重试：彻底收工，相位回 idle。
  LlmGiveup(LlmFailedData)
  /// 这些工具调用需要执行。
  ToolCall(Array[@message.ToolCall])
  /// 一个工具开始执行。
  ToolStart(@message.ToolCall)
  ToolProgress(ToolProgressData)
  /// 一个工具出结果。
  ToolResult(@message.ToolResultPart)
  /// 一批工具跑完了。
  ToolBatchDone(Int32)
  /// 轨迹节点已落盘（游标推回来）。
  SessionPersisted(Int32)
  /// 当前工具集变了（`tools.changed`）。**只改当前声明**；差额由下一次
  /// `AgentRun` 作为一条 system 消息追加到 messages 里。
  ToolsChanged(Array[PromptToolDefinition])
  /// 从 JSONL 恢复出来的会话。
  SessionRestored(SessionRestoredData)
  /// 清空对话 / 开新会话。
  ConversationReset(ConversationResetData)
  /// 开始一次上下文压缩。**不携带结果** —— 真正干活的是 effect（要花钱、要打网络），
  /// 结果从 `CompactDone` / `CompactFailed` 回来。
  CompactRequest(@compact.CompactReason)
  /// 压完了（或者「没什么可压」）：整份换掉 messages。
  CompactDone(CompactDoneData)
  /// 压失败：对话一个字都不动。
  CompactFailed(CompactFailedData)
  /// 改压缩参数（`settings.json` 的 `compaction` 段）。
  CompactSettingsChanged(@compact.Settings)
  /// 界面显示事件（翻页 / 滚动 / 面板）。只改 `state.ui`，
  /// 不进轨迹、不落盘、不发 Cmd；经 `Agent::dispatch_ui` 同步归约。
  Ui(UiAction)
} derive(Eq, Debug)

///|
/// 面板种类（模型 / 思考级别 / 会话恢复）。
pub(all) enum UiPickerKind {
  ModelPicker
  ThinkingPicker
  SessionPicker
} derive(Eq, Debug)

///|
/// 面板里的一项。内容来自 models.json / 会话目录，由界面层算好，
/// 打开时整体放进 action —— reducer 不读文件。
pub(all) struct UiPickerItem {
  label : String
  detail : String
  provider : String
  model_id : String
  level : String
  /// 会话恢复面板的路径（其余面板为空）。
  path : String
} derive(Eq, Debug)

///|
/// 打开一个面板的载荷。
pub(all) struct UiPickerData {
  kind : UiPickerKind
  title : String
  items : Array[UiPickerItem]
  /// 初始选中项（比如当前模型所在的行）。
  selected : Int32
} derive(Eq, Debug)

///|
/// 界面页：对话 / 轨迹。
pub(all) enum UiPane {
  UiChat
  UiTrace
} derive(Eq, Debug)

///|
/// UI 事件：只改界面的**显示**状态（哪一页、滚到哪、面板开着没有）。
///
/// 三条边界：
/// 1. 迁移只碰 `state.ui`，相位 / messages / trace 一个字不动 —— 轨迹与会话
///    文件因此一个字都不会多（「滚到第 40 行」不是发生过的事）。
/// 2. 接线不发 Cmd：UI 事件永远不引起 effect。
/// 3. 不走 `Agent::send` 的外部队列：经 `Agent::dispatch_ui` 同步归约，
///    生成中按键也能立即生效。
pub(all) enum UiAction {
  /// Ctrl+R：对话页 / 轨迹页互换。
  PageToggled
  /// Ctrl+O：工具输出与压缩摘要展开 / 折叠。
  ExpandToggled
  /// 相对滚动（正 = 往回看，负 = 往回跟，单位行）。
  Scrolled(UiPane, Int32)
  /// 跳到页顶。
  ScrollHome(UiPane)
  /// 回到底部跟随。
  ScrollEnd(UiPane)
  /// 打开面板（items 已由界面层算好）。
  PickerOpened(UiPickerData)
  /// 关闭面板（Esc / Ctrl+C / 确认之后）。
  PickerClosed
  /// 移动面板选中（±delta；越界夹回，Home / End 传极大 / 极小值即可）。
  PickerMoved(Int32)
} derive(Eq, Debug)

///|
pub fn UiAction::name(self : UiAction) -> String {
  match self {
    PageToggled => "ui.page"
    ExpandToggled => "ui.expand"
    Scrolled(_, _) => "ui.scroll"
    ScrollHome(_) | ScrollEnd(_) => "ui.scroll.jump"
    PickerOpened(_) => "ui.picker.open"
    PickerClosed => "ui.picker.close"
    PickerMoved(_) => "ui.picker.move"
  }
}

///|
/// action 的类型名（与 `TraceNodeKind` 的名字同一套风格）。
pub fn AgentAction::name(self : AgentAction) -> String {
  match self {
    PromptInit(_) => "prompt.init"
    ModelInit(_) => "model.init"
    ModelChanged(_) => "model.changed"
    ThinkingChanged(_) => "thinking.changed"
    UserMessage(_) => "user.message"
    QueueInput(_) => "queue.input"
    QueueDelivered(_) => "queue.delivered"
    QueueClear => "queue.clear"
    TurnStart => "turn.start"
    TurnEnd => "turn.end"
    TurnContinue => "turn.continue"
    AbortRequest => "abort.request"
    StepStart => "step.start"
    StepEnd(_) => "step.end"
    AgentRun(_) => "agent.run"
    LlmStarted => "llm.started"
    LlmDelta(_) => "llm.delta"
    LlmThinking(_) => "llm.thinking"
    LlmDone(_) => "llm.done"
    LlmFailed(_) => "llm.failed"
    LlmGiveup(_) => "llm.giveup"
    ToolCall(_) => "tool.call"
    ToolStart(_) => "tool/start"
    ToolProgress(_) => "tool.progress"
    ToolResult(_) => "tool.result"
    ToolBatchDone(_) => "tool.batch.done"
    SessionPersisted(_) => "session.persisted"
    ToolsChanged(_) => "tools.changed"
    SessionRestored(_) => "session.restored"
    ConversationReset(_) => "conversation.reset"
    CompactRequest(_) => "compact.request"
    CompactDone(_) => "compact.done"
    CompactFailed(_) => "compact.failed"
    CompactSettingsChanged(_) => "compact.settings"
    Ui(event) => event.name()
  }
}
