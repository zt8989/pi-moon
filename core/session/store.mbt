// 会话文件：JSONL 追加写 + 回放。
//
// 布局：只有一份文件 —— sessions/--<cwd 编码>--/<ISO 时间戳>_<id>.jsonl，
// 它是会话的唯一事实来源（header + 装载段 + add/close + 消息 + 压缩 + 投影）。
// trace JSONL 的格式就是 session 文件格式；独立的 trace 层级已消失。
//
// 写入是**增量**的：轨迹节点只在第一次出现时写一条完整的 `add`，之后闭合只
// 补一条 `close`；消息按条数游标追加。所以同一段对话重复 flush 不会重复写。
// 历史行永不重写：内容的覆盖靠 `project` 投影记录（见 transcript.mbt）。
//
// 调用方（CLI）在「一个回合跑完」后 flush 一次；这是刻意的时间粒度：写盘不是
// 环上的 action，不参与 reducer，也不打断流式输出。

///|
/// 从文件读回来的会话。
pub(all) struct LoadedSession {
  messages : Array[@message.Message]
  trace : @trace.TraceTree
  /// 装载段（head）：system prompt + 装载时那批工具。
  prompt : @action.PromptInitData?
  /// 中途 `tools.changed` 过的话，这里是**当前**工具集；没有就是 None。
  tools : Array[@action.PromptToolDefinition]?
  model : @action.ModelSpec?
  /// 已经 `add` 过的最大节点序号（`SessionPersisted` 的游标）。
  persisted_seq : Int32
  /// 会话 id（header 行的 `id`；旧格式文件没有 header，回退调用方传进来的那个）。
  session_id : String
  /// header 里的工作目录（旧格式没有，回退空串）。
  cwd : String
  /// 文件里全部 LLM 调用的累计：所有 `message` 记录里 assistant 的 usage
  /// （含后来被 compact 吞掉的）+ 每条 `compact` 记录里摘要调用的 usage。
  /// `project` 记录不解、不计（投影不是计费调用）；`compact.messages` 里的
  /// 消息不重复计（kept 尾巴此前已作为 `message` 记录计过）。
  usage : @message.Usage
}

///|
/// 追加写句柄。游标都在这里，不放 state：它们是「盘上写到哪了」的事实，
/// 不是 reducer 的状态。
///
/// 布局：**只有一份文件** —— `sessions/--<cwd>--/<时间戳>_<id>.jsonl`，
/// 它是会话的唯一事实来源（header + 装载段 + 轨迹 add/close + 消息 + 压缩 +
/// 投影）。trace JSONL 的格式直接作为 session 文件格式；独立的 trace 层级
/// 已消失（owner 指令：session 文件 = 原 trace 文件）。
pub(all) struct SessionWriter {
  /// 会话文件（事实来源，唯一一份）。
  file : String
  /// 会话 id（header 里写的就是它）。
  session_id : String
  /// header 是否写过（每个文件只写一次；恢复旧文件时不重写）。
  header_written : Bool
  message_cursor : Int32
  /// 上一次写过的模型（provider / model / thinking）。变了才再写一条。
  model_key : String
  /// 上一次写过的压缩代数。变了就说明压缩整段换掉了 messages。
  compaction_epoch : Int32
  /// 轨迹侧游标（add 过的最大 seq）与未闭合节点。
  node_cursor : Int32
  open_nodes : @ihm.HashMap[String, Bool]
  /// prompt.init / tools.changed 是否已经写过。
  trace_prompt_written : Bool
  trace_tools_key : String
  /// 模型游标。
  trace_model_key : String
}

///|
pub fn SessionWriter::new(
  file : String,
  session_id : String,
) -> SessionWriter {
  {
    file,
    session_id,
    header_written: false,
    message_cursor: 0,
    model_key: "",
    compaction_epoch: 0,
    node_cursor: 0,
    open_nodes: @ihm.HashMap::empty(),
    trace_prompt_written: false,
    trace_tools_key: "",
    trace_model_key: "",
  }
}

///|
/// 接上一个已有会话继续写：游标从文件里读到的位置开始，避免重写历史。
pub fn SessionWriter::restored(
  file : String,
  loaded : LoadedSession,
) -> SessionWriter {
  let mut open_nodes = @ihm.HashMap::empty()
  for id in loaded.trace.order {
    match loaded.trace.nodes.get(id) {
      Some(node) =>
        if node.status == @trace.Pending || node.ended_at is None {
          open_nodes = open_nodes.insert(id, true)
        }
      None => ()
    }
  }
  {
    file,
    session_id: loaded.session_id,
    // 恢复旧文件：header 已经在盘上，不重写。
    header_written: true,
    message_cursor: loaded.messages.length(),
    model_key: match loaded.model {
      Some(model) =>
        model_key_of_spec(model.provider, model.model_id, model.thinking_level)
      None => ""
    },
    // 从 0 起算：state 也是 0，于是恢复后第一次 flush 不会重写历史；
    // 之后每压缩一次，state 的 epoch 就会超过它，照常触发一次整份重写。
    compaction_epoch: 0,
    node_cursor: loaded.persisted_seq,
    open_nodes,
    trace_prompt_written: loaded.prompt is Some(_),
    trace_tools_key: tools_key_of(current_tools_of(loaded)),
    trace_model_key: match loaded.model {
      Some(model) =>
        model_key_of_spec(model.provider, model.model_id, model.thinking_level)
      None => ""
    },
  }
}

///|
/// 恢复时「当前工具集」：有 `tools.changed` 就用它，否则用 head。
fn current_tools_of(
  loaded : LoadedSession,
) -> Array[@action.PromptToolDefinition] {
  match loaded.tools {
    Some(tools) => tools
    None =>
      match loaded.prompt {
        Some(prompt) => prompt.tools
        None => []
      }
  }
}

///|
/// 工具集的指纹：名字 + 描述 + schema 都变了才需要重新声明。
fn tools_key_of(tools : Array[@action.PromptToolDefinition]) -> String {
  let parts : Array[String] = []
  for tool in tools {
    parts.push(
      tool.name + "\u{0000}" + tool.description + "\u{0000}" + tool.parameters,
    )
  }
  parts.join("\u{0001}")
}

///|
fn model_key_of_spec(
  provider : String,
  model_id : String,
  thinking_level : String,
) -> String {
  provider + "\u{0000}" + model_id + "\u{0000}" + thinking_level
}

///|
fn model_key_of_state(model : @state.ModelState) -> String {
  model_key_of_spec(model.provider, model.model_id, model.thinking_level)
}

///|
fn parent_dir(path : String) -> String {
  match path.rev_find("/") {
    Some(index) => if index == 0 { "/" } else { path[:index].to_owned() }
    None => "."
  }
}

///|
fn add_record(node : @trace.TraceNode, seq : Int32) -> String {
  jobj([("op", jstr("add")), ("seq", jint(seq)), ("node", encode_node(node))]).stringify()
}

///|
fn close_record(node : @trace.TraceNode) -> String {
  let ended_at = match node.ended_at {
    Some(value) => jint64(value)
    None => Json::null()
  }
  jobj([
    ("op", jstr("close")),
    ("id", jstr(node.id)),
    ("status", jstr(node.status.name())),
    ("ended_at", ended_at),
  ]).stringify()
}

///|
fn message_record(message : @message.Message) -> String {
  jobj([("op", jstr("message")), ("message", encode_message(message))]).stringify()
}

///|
/// 会话 header（pi 同形）：`{"type":"session","version":3,"id":…,"timestamp":…,"cwd":…}`。
fn session_header(session_id : String, cwd : String, ms : Int64) -> String {
  jobj([
    ("type", jstr("session")),
    ("version", jint(3)),
    ("id", jstr(session_id)),
    ("timestamp", jstr(file_timestamp(ms))),
    ("cwd", jstr(cwd)),
  ]).stringify()
}

///|
/// 把「还没落盘的部分」追加进轨迹文件（唯一事实来源），返回新的
/// `SessionPersisted` 游标。
///
/// 写入前会按需建父目录。重复调用是安全的：没有新内容就一行也不写。
/// **append-only**：历史行永不重写；会话内容的覆盖靠 `project` 投影记录。
pub async fn SessionWriter::flush(
  self : SessionWriter,
  state : @state.AgentState,
) -> (SessionWriter, Int32) {
  let lines : Array[String] = []
  let mut header_written = self.header_written
  let mut model_key = self.model_key
  let mut trace_model_key = self.trace_model_key
  let mut message_cursor = self.message_cursor
  let mut compaction_epoch = self.compaction_epoch
  let mut node_cursor = self.node_cursor
  let mut open_nodes = self.open_nodes
  let mut trace_prompt_written = self.trace_prompt_written
  let mut trace_tools_key = self.trace_tools_key
  if !header_written {
    lines.push(session_header(self.session_id, state.cwd, now_unix_ms()))
    header_written = true
  }
  if state.model.seeded {
    let key = model_key_of_state(state.model)
    if key != model_key {
      lines.push(encode_model_init(state.model).stringify())
      model_key = key
    }
  }
  // 压缩整段换掉了 messages：增量游标不再成立，写一条 `compact` 记录带上整份历史。
  // 回放时它会重置 messages，之后的 `message` 记录再从新历史的尾巴往下长。
  //
  // 投影保护：文件里若有生效投影（session patch），compact 内容用投影后的
  // 序列 —— 否则压缩会把投影静默抹掉（回放遇到 compact 会清空 refs）。
  if state.compaction_epoch != compaction_epoch {
    lines.push(
      encode_compaction(
        projection_merged(self.file, state.messages),
        match state.last_compaction {
          Some(record) => record.usage
          None => None
        },
      ).stringify(),
    )
    compaction_epoch = state.compaction_epoch
    message_cursor = state.messages.length()
  }
  // 消息按条数游标追加（没压缩过时 messages 只增长）。
  while message_cursor < state.messages.length() {
    lines.push(message_record(state.messages[message_cursor]))
    message_cursor = message_cursor + 1
  }
  // 装载段：prompt.init / tools.changed / model.init。
  if state.prompt.seeded {
    if !trace_prompt_written {
      lines.push(encode_prompt_init(state.prompt).stringify())
      trace_prompt_written = true
      trace_tools_key = tools_key_of(state.prompt.tools)
    } else {
      let key = tools_key_of(state.prompt.tools)
      if key != trace_tools_key {
        lines.push(encode_tools_changed(state.prompt.tools).stringify())
        trace_tools_key = key
      }
    }
  }
  if state.model.seeded {
    let key = model_key_of_state(state.model)
    if key != trace_model_key {
      lines.push(encode_model_init(state.model).stringify())
      trace_model_key = key
    }
  }
  // 新节点 → add；之前 add 过、现在闭合了 → close。
  for id in state.trace.order {
    match state.trace.nodes.get(id) {
      Some(node) => {
        let seq = @trace.node_seq(node.id)
        if seq > node_cursor {
          lines.push(add_record(node, seq))
          if node.status == @trace.Pending || node.ended_at is None {
            open_nodes = open_nodes.insert(id, true)
          }
          node_cursor = seq
        } else if open_nodes.contains(id) &&
          (node.status != @trace.Pending || node.ended_at is Some(_)) {
          lines.push(close_record(node))
          open_nodes = open_nodes.remove(id)
        }
      }
      None => ()
    }
  }
  let next : SessionWriter = {
    ..self,
    header_written,
    message_cursor,
    model_key,
    compaction_epoch,
    node_cursor,
    open_nodes,
    trace_prompt_written,
    trace_tools_key,
    trace_model_key,
  }
  if !lines.is_empty() {
    append_file(self.file, lines)
  }
  (next, node_cursor)
}

///|
/// 立即把 header 写进文件（幂等：已写过就不写），返回 header 已落盘的 writer。
///
/// `/api/new` 在把响应 id 交给浏览器**之前**调用：文件名里的 id 从响应那一刻
/// 起就有对应文件，不会产生「ok 但没有文件」的响应 id（R5-M1b）。之后第一次
/// `flush` 看到已写过 header，只补 model.init / 消息等内容。
pub async fn SessionWriter::init_file(
  self : SessionWriter,
  cwd : String,
) -> SessionWriter raise {
  if self.header_written {
    return self
  }
  append_file(self.file, [session_header(self.session_id, cwd, now_unix_ms())])
  { ..self, header_written: true }
}

///|
/// 现在的 Unix 毫秒（header 时间戳用）。落盘器不在环上，直接问系统时间。
fn now_unix_ms() -> Int64 {
  @sys.now()
}

///|
/// compact 内容的投影合并（真实压缩形状：`state.messages = [summary] + kept`）。
///
/// 关键事实：**文件是压缩前内存的前缀**（flush 逐回合追加），kept 是压缩前
/// 内存的**后缀**，而 CLI 自动压缩发生在 persist 之前 —— kept 几乎必然含
/// 本回合尚未 flush 的消息。所以对齐必须做「kept 前缀 ↔ 文件后缀」：
/// `kept[0..k) == acc.messages[R-k..R)`，k 从大往小找最大重叠。尾对尾比对
/// 在文件落后时第一条就不等（那是 B-1″ 的根因）。
///
/// 1. 原始视图对齐成功（k>0）→ 产出
///    `[summary] + 投影后对齐区间 + kept[k..]`（未 flush 的尾巴原样保留）；
///    对齐区间之前的条目若还有生效投影（含合成条目），它们落在被摘要吞掉
///    的历史上（`dropped` 提醒）；
/// 2. 原始对齐失败（典型：resume 后内存已含投影，replace 改过内容）→
///    改与**投影后视图**做同样的前缀↔后缀对齐，只要有一段重叠就说明内存
///    已经携带投影，直接用内存、不告警；
/// 2.5. 严格对齐全部失败（resume 已携带旧投影、文件里又多了本回合没进内存
///    的新投影，R5-m2）→ 逐槽位与投影后视图比对，只在带投影痕迹的条目上
///    （replace/delete 过的、insert_after 的合成条目）豁免失配，其余位置
///    逐字节相等才接受；接受后产出同分支 1 的合并形状 —— 新投影进 compact，
///    不再只剩一条告警。
/// 3. 兜底：仍有生效投影（deleted / projected_by / 合成条目）才置 `unmerged`；
///    文案如实陈述（compact 之后 project 行在回放中被跳过，session get
///    看不到）。
///
/// 提醒以标志返回（`projection_merged` 负责打印）：可测，也避免测试里靠
/// 抓 stderr 断言。
///|
struct ProjectionMergeOutcome {
  messages : Array[@message.Message]
  /// 有生效投影落在被摘要吞掉的历史上（内容已随摘要失效）。
  dropped : Bool
  /// 未能合并文件里的投影（兜底告警）。
  unmerged : Bool
}

///|
async fn projection_merge(
  file : String,
  messages : Array[@message.Message],
) -> ProjectionMergeOutcome {
  if messages.is_empty() {
    return { messages, dropped: false, unmerged: false }
  }
  let has_summary = match messages[0] {
    @message.UserMsg(part) => part.compaction_summary
    _ => false
  }
  let kept_start = if has_summary { 1 } else { 0 }
  if kept_start >= messages.length() {
    return { messages, dropped: false, unmerged: false }
  }
  let kept_length = messages.length() - kept_start
  // kept[i] 在 messages 里的下标（kept_start + i）。
  let kept = fn(index : Int) -> @message.Message {
    messages[kept_start + index]
  }
  let exists = @sys.exists(file) catch { _ => false }
  if !exists {
    return { messages, dropped: false, unmerged: false }
  }
  let text = @sys.read_text_lossy(file) catch {
    _ => return { messages, dropped: false, unmerged: false }
  }
  let acc = replay_file(text, "")
  let entries = apply_projects(acc)
  let raw_length = acc.messages.length()
  // 「kept 前缀 ↔ 序列后缀」的最大重叠：k 从 min(kept, raw) 往下找，
  // 第一个满足 kept[0..k) == 序列[-k..] 的就是最大重叠。
  let prefix_suffix_match = fn(
    other : Array[@message.Message],
  ) -> Int {
    let limit = if kept_length < other.length() {
      kept_length
    } else {
      other.length()
    }
    let mut candidate = limit
    while candidate > 0 {
      let mut same = true
      for index in 0..<candidate {
        if kept(index) != other[other.length() - candidate + index] {
          same = false
          break
        }
      }
      if same {
        return candidate
      }
      candidate = candidate - 1
    }
    0
  }
  // 对齐区间之前是否还有「可重打」的生效投影落在被摘要吞掉的历史上
  // （obs-2 降噪：纯 delete 不再提醒 —— 被删消息本来就不会回来，没有
  // 「压缩后重新 patch」可言；replace 的内容与 insert_after 的插入才会
  // 随摘要失效，提醒才有意义）。合成条目（insert_after 的产物，
  // projected_by 为空、未删除，只靠 ref.op 才认得出来）照旧提醒。
  let dropped_before = fn(region_start : Int) -> Bool {
    let mut dropped = false
    for index in 0..<region_start {
      let entry = entries[index]
      if entry.ref.op == "project" {
        dropped = true
        break
      }
      if entry.deleted {
        continue
      }
      for project in acc.projects {
        if project.action == "replace" && ref_matches(entry, project) {
          dropped = true
          break
        }
      }
      if dropped {
        break
      }
    }
    dropped
  }
  let merge_from = fn(region_start : Int, align : Int) -> Array[@message.Message] {
    let out : Array[@message.Message] = []
    if has_summary {
      out.push(messages[0])
    }
    // 对齐区间用投影后的视图（replace 换内容、delete 去掉、insert_after 跟锚）。
    for index in region_start..<entries.length() {
      let entry = entries[index]
      if !entry.deleted {
        out.push(entry.message)
      }
    }
    // 未 flush 的尾巴（kept[align..]）原样保留。
    for index in align..<kept_length {
      out.push(kept(index))
    }
    out
  }
  // 1) 原始视图对齐。
  let align = prefix_suffix_match(acc.messages)
  if align > 0 {
    let anchor = acc.refs[raw_length - align]
    let mut region_start = -1
    for index in 0..<entries.length() {
      let entry = entries[index]
      if entry.ref.line == anchor.line &&
        entry.ref.op == anchor.op &&
        entry.ref.index == anchor.index {
        region_start = index
        break
      }
    }
    if region_start >= 0 {
      let dropped = dropped_before(region_start)
      return { messages: merge_from(region_start, align), dropped, unmerged: false }
    }
  }
  // 2) 投影后视图对齐（resume 后再压缩：内存序列本身已含投影）。
  let projected_all = entries_messages(entries)
  // 前置守卫（R6-M3）：内存里不能藏着「文件已删除、内存还在」的消息 ——
  // 那是文件侧新 delete 还没进内存（P7）。视图对齐与槽位豁免都会把它当成
  // 「未 flush 的尾巴」原样保留，被删的消息静默复活。resume 时已回放进内存
  // 的老 delete 不受影响（原消息不在内存里）。被删条目的原消息（replace 后
  // 又 delete 时，条目现值是投影内容，也一并查）只要有一条还在 kept 里就拒
  // 绝合并，连同 2.5 一起转兜底告警。
  let kept_contains = fn(target : @message.Message) -> Bool {
    for index in 0..<kept_length {
      if kept(index) == target {
        return true
      }
    }
    false
  }
  // 真实条目在原始序列（acc.messages / acc.refs）里的下标：合成条目
  // （insert_after 的产物）会让 entries 的下标相对原始序列整体后移，
  // 按 ref 精确匹配找原位（找不到就是合成条目，返回 -1）。
  let raw_index_of = fn(entry_index : Int) -> Int {
    let entry = entries[entry_index]
    for index in 0..<acc.refs.length() {
      let raw = acc.refs[index]
      if raw.line == entry.ref.line &&
        raw.op == entry.ref.op &&
        raw.index == entry.ref.index {
        return index
      }
    }
    -1
  }
  let keeps_a_deleted_message = fn() -> Bool {
    for index in 0..<entries.length() {
      let entry = entries[index]
      if entry.deleted {
        let raw_index = raw_index_of(index)
        if raw_index >= 0 && kept_contains(acc.messages[raw_index]) {
          return true
        }
        if kept_contains(entry.message) {
          return true
        }
      }
    }
    false
  }
  let poisoned = keeps_a_deleted_message()
  if !poisoned {
    let projected_align = prefix_suffix_match(projected_all)
    if projected_align > 0 {
      return { messages, dropped: false, unmerged: false }
    }
  }
  // 2.5) 容忍槽位对齐（R5-m2；R6-M3 收紧豁免）：resume 已携带旧投影、文件里
  // 又多了本回合没进内存的**新 replace** 时，严格对齐全部失败（差异恰好在新
  // 投影的槽位上）。逐槽位比对投影后视图：
  // - 干净槽位必须逐字节相等，无关历史依然对不上，照旧走兜底告警；
  // - 只豁免**被 replace 过的真实消息槽位**，且比对对象是投影**前**的原文
  //   （acc.messages 同位）—— 内存持有旧版、文件持有新版，取新版就是合并；
  // - 合成条目（insert_after 的产物）与被删除条目会让位置位移，不参与豁免：
  //   位移类投影用槽位比对会静默丢消息 / 错位（R6-M3 P4/P5/P6/P8），内存与
  //   视图相等（resume 已带的老插入）才放行，否则连同 poisoned 一起转兜底。
  let view_entry : Array[Int] = []
  for index in 0..<entries.length() {
    if !entries[index].deleted {
      view_entry.push(index)
    }
  }
  let slot_same = fn(view_index : Int, kept_message : @message.Message) -> Bool {
    let entry_index = view_entry[view_index]
    let entry = entries[entry_index]
    if entry.ref.op == "project" || entry.projected_by.is_empty() {
      // 合成条目或干净槽位：只能逐字节相等（老插入内存里也有，正好对上）。
      return kept_message == projected_all[view_index]
    }
    // 被 replace 过的真实槽位：内存要么持有投影前原文（文件侧新 replace
    // 没进内存，比对原文，取新版就是合并），要么已携带旧投影（resume 回放
    // 进来的，与视图相等，取新版不变），要么持有这条槽位的**某个历史版本**
    // （R7-m2：patch A1→A1' → resume → 再 patch 同一条 A1→A1''，内存里是
    // 中间版本 A1'，既非原文也非当前视图 —— 文件里留着每次 replace 一条的
    // project 记录，即全部历史版本，任一相等即放行：内存版本只是这条槽位
    // 的旧投影，合并取最新版）。三者都不等说明内存对不上这个槽位的投影
    // 历史，失配。
    let raw_index = raw_index_of(entry_index)
    if raw_index >= 0 {
      if kept_message == acc.messages[raw_index] ||
        kept_message == projected_all[view_index] {
        return true
      }
      for project in acc.projects {
        if project.action == "replace" &&
          ref_matches(entries[entry_index], project) &&
          project.message is Some(version) &&
          version == kept_message {
          return true
        }
      }
      return false
    }
    false
  }
  let tolerant_align = fn() -> Int {
    let limit = if kept_length < projected_all.length() {
      kept_length
    } else {
      projected_all.length()
    }
    let mut candidate = limit
    while candidate > 0 {
      let mut same = true
      for index in 0..<candidate {
        let view_index = projected_all.length() - candidate + index
        if !slot_same(view_index, kept(index)) {
          same = false
          break
        }
      }
      if same {
        return candidate
      }
      candidate = candidate - 1
    }
    0
  }
  let tolerant = tolerant_align()
  if tolerant > 0 && !poisoned {
    let region_start = view_entry[projected_all.length() - tolerant]
    let merged = merge_from(region_start, tolerant)
    // 关于「合并账目校验」（R7-m3 删除）：曾在这里比对 merged.length() 与
    // 「summary + 区间存活条目 + kept 尾巴」的条数公式，但 merge_from 的输出
    // 条数按构造就是同一公式，比对恒真、是死代码；评审建议的
    // tolerant == region_live 同样是恒等式（region_start 取自
    // view_entry[len_view - tolerant]，区间内存活条目恰好就是对齐的那
    // tolerant 个视图槽）。任何由同一组对齐输入推出来的条数公式都只能是
    // 恒等式 —— 真正的防护在这里之前的逐槽判据：slot_same（干净槽位逐字节
    // 相等、被 replace 槽位只认原文/视图/历史版本）、poisoned（被删消息
    // 不得回流）与 dropped_before（区间前投影提醒），由 P1–P9 / Q 系列
    // 用例锁住；含删除条目与尾巴的合并条目数形状见 r7_store_wbtest。
    let dropped = dropped_before(region_start)
    return { messages: merged, dropped, unmerged: false }
  }
  // 3) 兜底：有生效投影才告警（含合成条目）。
  let mut has_live_projection = false
  for entry in entries {
    if entry.deleted || !entry.projected_by.is_empty() || entry.ref.op == "project" {
      has_live_projection = true
      break
    }
  }
  { messages, dropped: false, unmerged: has_live_projection }
}

///|
/// compact 落盘用的投影合并：合并结果 + 把提醒打到 stderr（落盘器不在环上）。
async fn projection_merged(
  file : String,
  messages : Array[@message.Message],
) -> Array[@message.Message] {
  let outcome = projection_merge(file, messages)
  if outcome.dropped {
    eprintln_sync(
      "[session] 部分投影落在被压缩吞掉的历史上，已随摘要失效；需要的话压缩后重新 patch",
    )
  }
  if outcome.unmerged {
    eprintln_sync(
      "[session] 本次 compact 未能合并文件里的投影（投影与内存不同源）；" +
      "被压缩吞掉的投影已失效，需要的话压缩后重新 patch",
    )
  }
  outcome.messages
}

///|
/// 落盘器不在环上，直接写 stderr（flush 是 effect，不在 reducer 里）。
async fn eprintln_sync(text : String) -> Unit {
  @sys.write_err(text + "\n") catch {
    _ => ()
  }
}

///|
/// 追加前的归一化前缀：文件已有内容但不以换行结尾时补一个 "\n"，
/// 避免把新记录粘到旧行上（崩溃留下的半行同理）。模拟与真实落盘共用，
/// 保证「先验证后落盘」里两边拼出的字节完全一致。
fn append_prefix(existing : String) -> String {
  if !existing.is_empty() && !existing.has_suffix("\n") {
    "\n"
  } else {
    ""
  }
}

///|
/// 追加写一个文件（按需建父目录）。
async fn append_file(
  path : String,
  lines : Array[String],
) -> Unit raise SessionError {
  let directory = parent_dir(path)
  if !(@sys.exists(directory) catch { _ => false }) {
    @sys.mkdir_p(directory) catch {
      err => raise SessionError::Write(path~, message=err.to_string())
    }
  }
  let mut prefix = ""
  if (@sys.exists(path) catch { _ => false }) {
    let existing = @sys.read_text_lossy(path) catch {
      _ => ""
    }
    prefix = append_prefix(existing)
  }
  let text = prefix + lines.join("\n") + "\n"
  @sys.write_text(path, text, append=true) catch {
    err => raise SessionError::Write(path~, message=err.to_string())
  }
}

///|
pub suberror SessionError {
  Write(path~ : String, message~ : String)
  /// 按 id 没找到会话文件（`--session <id>` 指向了一个不存在的会话）。
  NotFound(id~ : String)
}

///|
/// `Error` trait 对象的 `to_string` 走 `Show`：实现它让顶层错误处理打出来的是
/// 人话，而不是限定名。
impl Show for SessionError with fn output(self : SessionError, logger) {
  logger.write_string(self.to_string())
}

///|
pub fn SessionError::to_string(self : SessionError) -> String {
  match self {
    Write(path~, message~) => "无法写会话文件 " + path + "：" + message
    NotFound(id~) =>
      "没有找到会话 " +
      id +
      "（Web UI 侧栏可列出当前目录的会话；CLI 用 pi-moon --session <id> 恢复）"
  }
}

// ─── 回放 ────────────────────────────────────────────────────────────────────
///|
/// 一条对话消息在事实来源文件里的引用（`ref`）。
///
/// transcript 是**中间态**：每条消息都指回 JSONL 的具体一行，投影（patch）
/// 靠它定位原始记录 —— 原始行永不改写，覆盖只是往文件追加投影。
pub(all) struct MessageRef {
  /// 记录所在的 1-based 行号。
  line : Int
  /// 记录种类："message"（普通消息行）/" compact"（压缩记录携带的整份历史）/
  /// "project"（投影插入的合成消息）。
  op : String
  /// 来自 compact 记录时，消息在数组里的下标；其它 -1。
  index : Int
} derive(Eq, Debug)

///|
/// transcript 的一个条目：消息 + ref + 投影痕迹。
pub(all) struct TranscriptEntry {
  ref : MessageRef
  /// 当前生效的消息内容（被投影覆盖过的话是投影给的）。
  mut message : @message.Message
  /// 覆盖过本条内容的投影记录行号（原始内容仍在文件里，未删）。
  projected_by : Array[Int]
  /// 被投影删除的条目：不再进入交给 LLM 的 messages，但引用保留。
  mut deleted : Bool
} derive(Debug)

///|
/// 投影记录（回放时收集，读完统一按文件顺序应用）。
pub(all) struct ProjectRecord {
  /// 本条投影记录所在的行号。
  line : Int
  /// 目标记录的行号。
  target_line : Int
  /// 目标的 op（"message" / "compact" / "project"）；空串 = 不限。
  target_op : String
  /// 目标在 compact 批内的下标；-1 = 不限。
  target_index : Int
  /// replace | delete | insert_after。
  action : String
  /// replace / insert_after 携带的新消息。
  message : @message.Message?
  ts : Int64
  by : String
  reason : String
} derive(Debug)

///|
/// 回放累积器。字段都可变（回放是逐行的命令式过程）。
struct ReplayAcc {
  mut trace : @trace.TraceTree
  mut prompt : @action.PromptInitData?
  mut tools : Array[@action.PromptToolDefinition]?
  mut model : @action.ModelSpec?
  mut persisted_seq : Int32
  mut saw_record : Bool
  mut header_id : String?
  mut header_cwd : String?
  /// 回放期间累计的用量（message 记录的 assistant usage + compact 记录的摘要 usage）。
  mut usage_sum : @message.Usage
  /// 投影前的原始消息序列与它们的 ref（两条数组按下标对齐）。
  messages : Array[@message.Message]
  refs : Array[MessageRef]
  projects : Array[ProjectRecord]
}

///|
fn replay_acc_new(session_id : String) -> ReplayAcc {
  {
    trace: @trace.create_trace_tree(session_id),
    prompt: None,
    tools: None,
    model: None,
    persisted_seq: 0,
    saw_record: false,
    header_id: None,
    header_cwd: None,
    usage_sum: @message.zero_usage,
    messages: [],
    refs: [],
    projects: [],
  }
}

///|
/// header 行（"type":"session"）：记录 id / cwd，不作为任何 op 处理。
fn replay_header(obj : Map[String, Json], acc : ReplayAcc) -> Unit {
  if field_string_or(obj, "type", "") == "session" {
    let id = field_string_or(obj, "id", "")
    if !id.is_empty() {
      acc.header_id = Some(id)
    }
    let cwd = field_string_or(obj, "cwd", "")
    if !cwd.is_empty() {
      acc.header_cwd = Some(cwd)
    }
  }
}

///|
/// message 记录：解码入列（宽松；坏行跳过）。assistant 带 usage 的加进累计。
fn replay_message_op(obj : Map[String, Json], acc : ReplayAcc, line_no : Int) -> Unit {
  match decode_message(obj_field(obj, "message")) {
    Some(message) => {
      match message {
        @message.AssistantMsg(part) =>
          match part.usage {
            Some(usage) => acc.usage_sum = @message.add_usage(acc.usage_sum, usage)
            None => ()
          }
        _ => ()
      }
      acc.messages.push(message)
      acc.refs.push({ line: line_no, op: "message", index: -1 })
    }
    None => ()
  }
}

///|
/// 压缩记录：整份替换历史（之前的 message 记录作废）。摘要调用的 usage
/// （记录级字段）加进累计；`compact.messages` 里的 usage 不加 —— kept 尾巴
/// 此前已作为 `message` 记录计过一次，再加就重复。
fn replay_compact_op(json : Json, line_no : Int, acc : ReplayAcc) -> Unit {
  match compaction_usage(json) {
    Some(usage) => acc.usage_sum = @message.add_usage(acc.usage_sum, usage)
    None => ()
  }
  match decode_compaction(json) {
    Some(replaced) => {
      acc.messages.clear()
      acc.refs.clear()
      let mut index = 0
      for message in replaced {
        acc.messages.push(message)
        acc.refs.push({ line: line_no, op: "compact", index })
        index = index + 1
      }
    }
    None => ()
  }
}

///|
/// 投影记录：append-only 的覆盖语义。只收集，读完统一应用。
fn replay_project_op(obj : Map[String, Json], line_no : Int, acc : ReplayAcc) -> Unit {
  let target = field_object(obj, "target")
  let target_line = match target {
    Some(target) => field_int(target, "line").unwrap_or(-1)
    None => -1
  }
  let target_op = match target {
    Some(target) => field_string_or(target, "op", "")
    None => ""
  }
  let target_index = match target {
    Some(target) => field_int(target, "index").unwrap_or(-1)
    None => -1
  }
  let action = field_string_or(obj, "action", "")
  if target_line <= 0 {
    return
  }
  let message = match action {
    "replace" | "insert_after" =>
      match decode_message(obj_field(obj, "message")) {
        Some(message) => Some(message)
        None => return
      }
    _ => None
  }
  acc.projects.push({
    line: line_no,
    target_line,
    target_op,
    target_index,
    action,
    message,
    ts: field_int64(obj, "ts").unwrap_or(0L),
    by: field_string_or(obj, "by", ""),
    reason: field_string_or(obj, "reason", ""),
  })
}

///|
/// 回放一行。`line_no` 是这一行在文件里的 1-based 行号（ref 用）。
/// 坏行（截断的半行、不认识的 op）直接跳过。
fn replay_line(line : String, line_no : Int, acc : ReplayAcc) -> Unit {
  let line = line.trim()
  if line.is_empty() {
    return
  }
  let json = @json.parse(line) catch { _ => return }
  let obj = match json {
    Object(obj) => obj
    _ => return
  }
  acc.saw_record = true
  replay_header(obj, acc)
  match field_string_or(obj, "op", "") {
    "add" => {
      let seq = field_int(obj, "seq").unwrap_or(0)
      match decode_node(obj_field(obj, "node")) {
        Some(node) => {
          acc.trace = @trace.restore_node(acc.trace, node, seq)
          if seq > acc.persisted_seq {
            acc.persisted_seq = seq
          }
        }
        None => ()
      }
    }
    "close" => {
      let id = field_string_or(obj, "id", "")
      let status = match
        @trace.TraceNodeStatus::from_name(field_string_or(obj, "status", "")) {
        Some(status) => Some(status)
        None => None
      }
      let ended_at = field_int64(obj, "ended_at")
      if !id.is_empty() {
        acc.trace = @trace.patch_node(acc.trace, id, status?, ended_at?)
      }
    }
    "message" => replay_message_op(obj, acc, line_no)
    "prompt.init" => acc.prompt = decode_prompt_init(json)
    "tools.changed" => acc.tools = decode_tools_changed(json)
    "model.init" => acc.model = decode_model_init(json)
    // 压缩记录：整份替换历史（之前的 message 记录作废）。
    "compact" => replay_compact_op(json, line_no, acc)
    // 投影记录：append-only 的覆盖语义。只收集，读完统一应用。
    "project" => replay_project_op(obj, line_no, acc)
    _ => ()
  }
}

///|
/// transcript 侧的一行（规划 §5.9）：轨迹行（add / close，字节大头）与
/// 装载段（prompt.init / tools.changed）在 op 判明后立刻丢弃 —— session
/// get 不还原轨迹树与装载段，不用替它们付解码钱。行首前缀预判连 JSON
/// 解析都省掉：本项目落盘的记录键序固定（op 在行首，见 store.mbt 的
/// 行序列化），前缀没接住（空白前缀 / 外部写法）还有下面的 op 判断兜底。
fn replay_line_for_transcript(
  line : String,
  line_no : Int,
  acc : ReplayAcc,
) -> Unit {
  if line.has_prefix("{\"op\":\"add\"") || line.has_prefix("{\"op\":\"close\"") {
    return
  }
  let line = line.trim()
  if line.is_empty() {
    return
  }
  let json = @json.parse(line) catch { _ => return }
  let obj = match json {
    Object(obj) => obj
    _ => return
  }
  acc.saw_record = true
  match field_string_or(obj, "op", "") {
    "add" | "close" | "prompt.init" | "tools.changed" => return
    _ => ()
  }
  replay_header(obj, acc)
  match field_string_or(obj, "op", "") {
    "message" => replay_message_op(obj, acc, line_no)
    "model.init" => acc.model = decode_model_init(json)
    "compact" => replay_compact_op(json, line_no, acc)
    "project" => replay_project_op(obj, line_no, acc)
    _ => ()
  }
}

///|
/// get 专用轻量回放（规划 §5.9）：read_transcript 只要 header id、
/// message 条目、project、model.init 与 compact；轨迹行与装载段全部
/// 丢掉。完整回放（轨迹树 / 装载段 / persisted_seq）仍走 replay_file
/// —— load_session 的语义不变；功能④完整缓存已拍板不做。
fn replay_for_transcript(text : String, session_id : String) -> ReplayAcc {
  let acc = replay_acc_new(session_id)
  let mut line_no = 0
  for line in text.split("\n") {
    line_no = line_no + 1
    replay_line_for_transcript(line.to_owned(), line_no, acc)
  }
  acc
}

///|
/// 目标条目匹配：line 必须相等；op / index 给了就必须相等。
/// compact 批的一行携整份历史，多条目共享同一行 —— 不给 index 无法消歧。
fn ref_matches(entry : TranscriptEntry, project : ProjectRecord) -> Bool {
  if entry.ref.line != project.target_line {
    return false
  }
  if !project.target_op.is_empty() && entry.ref.op != project.target_op {
    return false
  }
  if project.target_index >= 0 && entry.ref.index != project.target_index {
    return false
  }
  true
}

///|
/// 回放完一份文件：统一应用投影（按文件顺序），得到 transcript 条目。
///
/// 投影语义：
/// - `replace`：目标条目的消息换成投影给的（`projected_by` 记下投影行号）；
/// - `delete`：目标条目标记删除（不再进 messages，引用保留）；
/// - `insert_after`：在目标条目后面插一条合成条目（ref 指向投影行自己）。
///   同一锚多次 insert_after 按文件顺序排（A, C, D）；锚是合成条目时紧挨它、
///   在它的兄弟之前（L2, A, C, B）—— 靠记每条合成条目的父锚区分两种。
///
/// 定位规则：按 `{line, op, index}` 三元组匹配。目标行不存在 / 一行多条
/// 却没给 index（无法消歧）/ 目标已被删除时，投影被跳过 —— 与坏行同口径：
/// 不炸，只忽略。重复 delete 同样记录到 `projected_by`，审计链不断。
fn apply_projects(acc : ReplayAcc) -> Array[TranscriptEntry] {
  let entries : Array[TranscriptEntry] = []
  for index in 0..<acc.messages.length() {
    entries.push({
      ref: acc.refs[index],
      message: acc.messages[index],
      projected_by: [],
      deleted: false,
    })
  }
  // 合成条目（insert_after 的产物）的父锚：`"line:op"`。区分「锚的子条目」与
  // 「锚的兄弟」—— 同一锚多次 insert_after 要按文件顺序排在各自的子条目之后
  // （A, C, D），而链式 insert_after 某合成条目要紧挨它、在它的兄弟之前
  // （L2, A, C, B）。光看 ref.op == "project" 分不开这两种（R3 m-2 / R4 m-8）。
  let parent_of : Map[String, MessageRef] = Map([])
  let anchor_key = fn(ref : MessageRef) -> String {
    ref.line.to_string() + ":" + ref.op
  }
  for project in acc.projects {
    // 目标条目在 entries 里的位置：按完整 ref 匹配。
    let matches : Array[Int] = []
    for index in 0..<entries.length() {
      if ref_matches(entries[index], project) {
        matches.push(index)
      }
    }
    // 一行多条且没给 index：无法消歧，跳过。
    if matches.is_empty() {
      continue
    }
    if project.target_index < 0 && matches.length() > 1 {
      continue
    }
    let at = matches[0]
    match project.action {
      "replace" =>
        match project.message {
          Some(message) => {
            let entry = entries[at]
            if !entry.deleted {
              entry.message = message
              entry.projected_by.push(project.line)
            }
          }
          None => ()
        }
      "delete" => {
        let entry = entries[at]
        entry.deleted = true
        entry.projected_by.push(project.line)
      }
      "insert_after" =>
        match project.message {
          Some(message) => {
            // 插入点：跳过锚点之后、本投影之前已插进来的、**本锚的后代子树**
            //（沿 parent_of 链判断，含孙节点及更深，R5-m3：L2,A,B,C 不是
            // L2,A,C,B）；锚的兄弟（同一真实锚下的其它插入，不在本锚的后代
            // 链上）不跳 ——「insert_after 某合成条目」就是紧挨它、在兄弟之前
            //（L2, A, C, B）。同一锚的多次插入互为后代（parent 都是本锚），
            // 按文件顺序排在彼此之后（A, C, D）。父链来自文件顺序，
            // 每条合成条目的父锚都已存在，无环。
            let anchor_ref = entries[at].ref
            let is_descendant = fn(child : MessageRef) -> Bool {
              let mut current = parent_of.get(anchor_key(child))
              while current is Some(parent) {
                if parent == anchor_ref {
                  return true
                }
                current = parent_of.get(anchor_key(parent))
              }
              false
            }
            let mut point = at + 1
            while point < entries.length() &&
              entries[point].ref.op == "project" &&
              entries[point].ref.line <= project.line &&
              is_descendant(entries[point].ref) {
              point = point + 1
            }
            let ref : MessageRef = {
              line: project.line,
              op: "project",
              index: -1,
            }
            parent_of.set(anchor_key(ref), entries[at].ref)
            entries.insert(
              point,
              { ref, message, projected_by: [], deleted: false },
            )
          }
          None => ()
        }
      _ => ()
    }
  }
  entries
}

///|
/// transcript 条目 → 交给 LLM 的 messages（删掉被投影删除的条目）。
pub fn entries_messages(entries : Array[TranscriptEntry]) -> Array[@message.Message] {
  let out : Array[@message.Message] = []
  for entry in entries {
    if !entry.deleted {
      out.push(entry.message)
    }
  }
  out
}

///|
/// 读完一份事实来源文件（含投影应用）。
///
/// 校验是宽松的：坏行跳过、无效投影跳过 —— 回放永远能给出「目前为止最好的
/// 会话」。完整性校验（patch 之后能不能安全交给 LLM）在 `transcript.mbt` 里
/// 单独做，那里才需要严格。
fn replay_file(text : String, session_id : String) -> ReplayAcc {
  let acc = replay_acc_new(session_id)
  let mut line_no = 0
  for line in text.split("\n") {
    line_no = line_no + 1
    replay_line(line.to_owned(), line_no, acc)
  }
  acc
}

///|
/// 读一个会话文件（sessions/ 目录下的 JSONL，唯一事实来源）。
/// 文件不存在 / 空文件返回 None（当新会话）。
pub async fn load_session(path : String, session_id : String) -> LoadedSession? {
  // 集成说明：旧接口的 `trace_path?` 参数随独立轨迹层级一起消失 —— 会话文件
  // 本身就是原 trace JSONL（含轨迹记录），不再有 traces/ 同名兄弟文件可寻。
  let exists = @sys.exists(path) catch { _ => false }
  if !exists {
    return None
  }
  let text = @sys.read_text_lossy(path) catch { _ => return None }
  let acc = replay_file(text, session_id)
  if !acc.saw_record {
    return None
  }
  let entries = apply_projects(acc)
  Some({
    messages: entries_messages(entries),
    trace: @trace.recompute_tip(acc.trace),
    prompt: acc.prompt,
    tools: acc.tools,
    model: acc.model,
    persisted_seq: acc.persisted_seq,
    session_id: match acc.header_id {
      Some(id) => id
      None => session_id
    },
    cwd: acc.header_cwd.unwrap_or(""),
    usage: acc.usage_sum,
  })
}
/// 目录里最新的一个会话文件（`--continue` 用）。
///
/// 文件名以定长 ISO 时间戳开头，所以字典序 = 时间序。
pub async fn latest_session(directory : String) -> String? {
  let entries = @sys.readdir(directory) catch { _ => return None }
  let mut best : String? = None
  for entry in entries {
    if !entry.has_suffix(".jsonl") {
      continue
    }
    best = match best {
      Some(current) =>
        if entry.compare(current) > 0 {
          Some(entry)
        } else {
          Some(current)
        }
      None => Some(entry)
    }
  }
  match best {
    Some(name) => Some(directory + "/" + name)
    None => None
  }
}

///|
/// 工作目录 → 目录名（与 pi 的 `encodeCwd` 同一规则）：
/// `C:\Users\me\proj` → `--C--Users-me-proj--`（与 pi 的 encodeCwd 同一规则）。sessions/ 目录名用。
pub fn encode_cwd(cwd : String) -> String {
  let mut text = cwd.replace_all(old="\\", new="/")
  if text.has_prefix("/") {
    text = text[1:].to_owned()
  }
  "--" +
  text
  .replace_all(old="/", new="-")
  .replace_all(old=":", new="-") +
  "--"
}

///|
/// 毫秒时间戳 → ISO 文件名片段（与 pi 的 `fileTimestamp` 同一规则）：
/// `2026-10-25T05:42:16.901Z` → `2026-10-25T05-42-16-901Z`。
pub fn file_timestamp(ms : Int64) -> String {
  // 毫秒 → 各字段。用 Julian 日数算日期（不用月份天数表，闰年免了）。
  let days = ms / 86400000L
  let mut z = days + 719468L
  let era = z / 146097L
  let doe = z - era * 146097L
  let yoe = (doe - doe / 1460L + doe / 36524L - doe / 146096L) / 365L
  let year = yoe + era * 400L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let day = doy - (153L * mp + 2L) / 5L + 1L
  let month = if mp < 10L { mp + 3L } else { mp - 9L }
  let year = if month <= 2L { year + 1L } else { year }
  z = ms % 86400000L
  let hour = z / 3600000L
  let minute = z / 60000L % 60L
  let second = z / 1000L % 60L
  let millis = z % 1000L
  let pad2 = fn(value : Int64) -> String {
    if value < 10L {
      "0" + value.to_string()
    } else {
      value.to_string()
    }
  }
  let pad3 = fn(value : Int64) -> String {
    if value < 10L {
      "00" + value.to_string()
    } else if value < 100L {
      "0" + value.to_string()
    } else {
      value.to_string()
    }
  }
  year.to_string() +
  "-" +
  pad2(month) +
  "-" +
  pad2(day) +
  "T" +
  pad2(hour) +
  "-" +
  pad2(minute) +
  "-" +
  pad2(second) +
  "-" +
  pad3(millis) +
  "Z"
}

///|
/// 会话 / 轨迹文件名：`<ISO 时间戳>_<id>.jsonl`（与 pi 同一形状）。
pub fn session_file_name(session_id : String, ms : Int64) -> String {
  file_timestamp(ms) + "_" + session_id + ".jsonl"
}

///|
/// 从文件名取 id：`<时间戳>_<id>.jsonl` → id；裸 `<id>.jsonl` 也认。
pub fn session_id_from_path(path : String) -> String {
  let name = match path.rev_find("/") {
    Some(index) => path[index + 1:].to_owned()
    None => path
  }
  let name = if name.has_suffix(".jsonl") {
    name[:name.length() - 6].to_owned()
  } else {
    name
  }
  // `<时间戳>_<id>`：第一个下划线之后是 id（时间戳本身不含下划线）。
  match name.find("_") {
    Some(index) => name[index + 1:].to_owned()
    None => name
  }
}

///|
/// 在目录里按 id 找文件：`<任意时间戳>_<id>.jsonl`，多个候选取文件名最大的
/// （时间戳定长，字典序 = 时间序）。也认裸 `<id>.jsonl`（旧形状）。找不到返回 None。
pub async fn find_file_by_id(directory : String, id : String) -> String? {
  if id.is_empty() {
    return None
  }
  let suffix = "_" + id + ".jsonl"
  let entries = @sys.readdir(directory) catch {
    _ => return None
  }
  let mut best : String? = None
  for entry in entries {
    let hit = entry.has_suffix(suffix) || entry == id + ".jsonl"
    if hit {
      best = match best {
        Some(current) =>
          if entry.compare(current) > 0 {
            Some(entry)
          } else {
            Some(current)
          }
        None => Some(entry)
      }
    }
  }
  match best {
    Some(name) => Some(directory + "/" + name)
    None => None
  }
}

///|
/// 新会话 id：时间有序的 UUIDv7（与 pi 同一形状，粘给 pi 的 `--session` 也能用）。
/// 上游没有现成的 uuid 包，这里用 `@random` 自己拼：48 位毫秒时间戳 + 版本 7 +
/// 变体位 + 随机数。
///
/// 随机位必须真的随机：生成器用 `@random.Rand()`（从平台熵 `@env.rand(32)` 取种，
/// 拿不到熵时 core 自己回落固定 seed），**不能**用无参 `chacha8()` —— 它的
/// 默认 seed 是常量，每次 new 一个同 seed 生成器，随机 74 位就恒为常量，id 退化
/// 成毫秒的纯函数（R4 M-2：并行启动的两个进程落在同一毫秒就写进同一个文件）。
pub fn new_session_id(now_ms : Int64) -> String {
  let rand = @random.Rand::Rand()
  let bytes : Array[Byte] = []
  let mut index = 0
  while index < 16 {
    bytes.push((rand.int(limit=256).reinterpret_as_uint() & 0xFFU).to_byte())
    index = index + 1
  }
  // 前 6 字节 = 毫秒时间戳（大端）。
  let mut shift = 40
  let mut position = 0
  while shift >= 0 {
    bytes[position] = ((now_ms >> shift) & 0xFFL).to_int().to_byte()
    position = position + 1
    shift = shift - 8
  }
  // 版本 7（高 4 位）。
  bytes[6] = ((bytes[6].to_int() & 0x0F) | 0x70).to_byte()
  // 变体 10xx。
  bytes[8] = ((bytes[8].to_int() & 0x3F) | 0x80).to_byte()
  let hex = fn(value : Int32) -> String {
    let digits = "0123456789abcdef"
    match digits.get_char(value) {
      Some(character) => character.to_string()
      None => "0"
    }
  }
  let mut out = ""
  for at in 0..<16 {
    let value = bytes[at].to_int()
    if at == 4 || at == 6 || at == 8 || at == 10 {
      out = out + "-"
    }
    out = out + hex(value / 16) + hex(value % 16)
  }
  out
}

///|
/// 会话文件的目录布局（与 pi 对齐 —— session 文件就是原 trace JSONL，
/// 独立的 trace 层级已消失）：
///
/// ```text
/// <agent dir>/
///   sessions/--<cwd 编码>--/<ISO 时间戳>_<id>.jsonl     唯一事实来源
/// ```
pub(all) struct SessionPaths {
  /// 会话文件路径（事实来源）。
  file : String
  /// 会话 id（文件名用它）。
  id : String
} derive(Debug)

///|
/// 新会话文件路径。
pub fn new_session_paths(
  agent_dir : String,
  cwd : String,
  now_ms : Int64,
) -> SessionPaths {
  let id = new_session_id(now_ms)
  let encoded = encode_cwd(cwd)
  let name = session_file_name(id, now_ms)
  { file: agent_dir + "/sessions/" + encoded + "/" + name, id, }
}

///|
/// 已知 id（或路径）时找文件：先按 id 扫 cwd 对应目录，再退到其它 cwd 目录
/// 扫一遍（会话可能是在别的目录里建的）。都找不到时用 cwd 目录拼新形状。
pub async fn resolve_session_paths(
  agent_dir : String,
  cwd : String,
  id : String,
) -> SessionPaths raise SessionError {
  let encoded = encode_cwd(cwd)
  let sessions_root = agent_dir + "/sessions"
  let session_file = match
    (find_file_by_id(sessions_root + "/" + encoded, id) catch { _ => None }) {
    Some(path) => Some(path)
    None => {
      // cwd 目录里没有：扫其它 --<cwd>-- 目录（找不到要出声，见 load 侧）。
      let entries = @sys.readdir(sessions_root) catch {
        _ => []
      }
      let mut hit : String? = None
      for directory in entries {
        if directory.has_prefix("--") && directory.has_suffix("--") {
          match
            (find_file_by_id(sessions_root + "/" + directory, id) catch {
              _ => None
            }) {
            Some(path) => {
              hit = Some(path)
              break
            }
            None => ()
          }
        }
      }
      hit
    }
  }
  match session_file {
    Some(path) => { file: path, id, }
    None =>
      // 没有就报错（调用方决定是报错还是当新会话）。
      raise SessionError::NotFound(id~)
  }
}

///|
/// 新会话文件路径（旧形状，`<dir>/<毫秒时间戳>.jsonl`）—— 只剩测试在用。
pub fn new_session_path(directory : String, timestamp : Int64) -> String {
  directory + "/" + timestamp.to_string() + ".jsonl"
}
