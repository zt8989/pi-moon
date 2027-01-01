// 页面会话 ↔ 内核会话绑定（issue #37 新会话 + #38 多会话并行）。
//
// 每个页面会话（x-pi-moon-session 头）对应注册表里的一个条目：条目 = 自己的
// Agent + SessionWriter + observer + 事件日志 + 中断标志 + 落盘游标。不同条目
// 的回合真同时跑；同一条目同一时刻只有一个 run()（running 标志）。
//
// 绑定语义（首次出现时三选一）：
//   - 收养：0 号条目（启动 Agent）还匿名且内核无消息（或索引指向它的文件）→
//     直接改 0 号的 page_id，不新建 Agent / 文件；
//   - 盘装：索引里有这条绑定 → resolve_session_paths + load_session（带
//     trace_path）+ SessionRestored 装回；
//   - 新建：#37 —— 新文件对 + 新 Agent，不再借 ConversationReset 重置。
//
// 生命周期：
//   - 回合由「每回合一个驱动任务」推进（web_turn_spawn）；SSE 连接只是日志
//     读者（webpage_stream.mbt），断开不影响回合，回合照常落盘。
//   - 注册表 LRU：软目标 WEB_AGENT_CACHE，只淘汰空闲条目；硬上限
//     WEB_AGENT_MAX，超出且无空闲可淘汰 → 503。
//   - 删会话 = 解绑（web_unbind_entry）：移出注册表 + 索引写墓碑，文件保留。
//   - 重启恢复 = 索引 + 懒加载：启动只装索引，条目首次被请求时才盘装。

///|
/// 软目标：条目数超过它就淘汰最久未用的**空闲**条目。
const WEB_AGENT_CACHE : Int = 16

///|
/// 硬上限：到了且没得淘汰 → 503。
const WEB_AGENT_MAX : Int = 32

///|
/// 同会话排队等待的绝对上限：上一回合仍在后台生成时，排队流最多等这么久。
const WEB_FOLLOWUP_WAIT_MS : Int = 180000

///|
/// 一个页面会话 = 一个内核会话 = 一个 Agent（自己的写句柄、事件日志、中断标志）。
struct KernelSession {
  /// 页面会话 id（已校验）；"" = 匿名（0 号，启动时的那个）。
  page_id : @ref.Ref[String]
  /// 内核会话文件对；--no-session 为 None。
  paths : @session.SessionPaths?
  /// 这对文件的写游标。
  writer : @ref.Ref[@session.SessionWriter?]
  /// 这条会话自己的 Agent（独立队列、独立预算、独立 observer）。
  /// mut：预算耗尽时 web_recycle_agent 换新 Agent。
  mut agent : @runtime.Agent
  /// 这条会话自己的中断标志：effect 表的 should_abort 读它；只由 /api/abort 置真
  /// （新回合开工时 observer 复位）。
  abort : @ref.Ref[Bool]
  /// 本回合没人在看（per-turn 自主收尾）：最后一个读者离开且回合仍在跑时置真，
  /// 新回合开工按当时读者重估，回合结束清零；中途挂读者不清（粘到回合结束 ——
  /// 中途挂上的通常是排队请求的读者，它跳过当前回合的事件，当前回合的问题
  /// 仍无人能答）。effect 组装请求时读它决定是否附自主收尾 note。与 abort
  /// 同源规则：0 号条目必须与 main 传入的是同一个 Ref。
  unattended : @ref.Ref[Bool]
  /// 事件日志：observer 同步追加；SSE 读者各持绝对游标（base + 下标）。
  events : @ref.Ref[Array[@action.AgentAction]]
  /// events[0] 的绝对序号（裁剪前缀时前移）。
  base : @ref.Ref[Int]
  /// 在读的 SSE 读者：(读者 id, 绝对游标)。裁剪以最小游标为准。
  readers : @ref.Ref[Array[(Int, @ref.Ref[Int])]]
  /// 会话文件需要落盘（TurnEnd / 工具结果之后置真，janitor 消费）。
  dirty : @ref.Ref[Bool]
  /// 有一笔落盘在飞（janitor / 淘汰 / 解绑都在 registry_lock 下，互斥只是防御）。
  persisting : @ref.Ref[Bool]
  /// 有一个回合驱动任务在跑（Agent 正被 run()）；为真的条目不可淘汰。
  running : @ref.Ref[Bool]
  /// 最近一次被请求用到的时间（LRU 依据）。
  last_used : @ref.Ref[Int64]
}

///|
/// Web 模式按需造 Agent：main.mbt 把启动上下文（配置、装载段、effect 表、宿主）
/// 闭包进来。0 号条目与后续条目都经它造，保证 hooks / effect 表同一套。
struct WebAgentFactory {
  /// restore 有值 → SessionRestored 装回；没有 → seed（prompt.init + model.init）。
  /// abort 是这个 Agent 自己的中断标志；unattended 是它自己的「没人看」标志
  /// （hooks 读，条目与工厂必须同一份，同 abort 的同源规则）。第五个参数是
  /// 会话文件路径（state 的 session_path，工具执行时注入为 PI_MOON_SESSION ——
  /// 自会话编辑的集成口径；--no-session 传空串）。造出来的 Agent 没有驱动任务，
  /// 工厂内部用 send 是安全的；observer 由调用方（web_attach_observer）另挂。
  create : async (
    String,
    @action.SessionRestoredData?,
    @ref.Ref[Bool],
    @ref.Ref[Bool],
    String,
  ) -> @runtime.Agent
}

///|
/// Web 模式的共享状态：注册表 + 两把锁 + 索引 + 工厂。
struct WebShared {
  /// 往 Web 服务的任务组投任务。必须 allow_failure=true：子任务抛错不能拖垮整组
  /// （任务组是结构化并发，一个子任务异常会整组取消）。
  spawn : (async () -> Unit) -> Unit
  /// 条目注册表；[0] 是 0 号条目（匿名，启动 Agent），永不淘汰。
  sessions : @ref.Ref[Array[KernelSession]]
  /// 注册表结构变更（建 / 淘汰 / 解绑）互斥；创建过程 await 盘装，所以是异步锁。
  /// janitor 每周期也持它遍历，保证落盘与结构变更不交错。
  registry_lock : @async.Mutex
  /// 落盘根目录（<agent dir>）；--no-session 为 None：照样绑定，只是不开文件。
  session_root : String?
  /// 索引（<agent dir>/web-bindings.jsonl）装入的 page id → 内核会话 id。
  bindings : @ref.Ref[Array[(String, String)]]
  /// 盘装缺段时的兜底（启动 Agent 的 prompt / model）。
  seed_data : @action.SessionRestoredData
  factory : WebAgentFactory
  /// 自动压缩开关（R6-m2 集成）：来自 `settings.json` 的 `compaction.enabled`，
  /// 驱动任务在回合完全停下后调 maybe_auto_compact 用。
  compaction_enabled : Bool
}

///|
/// 读者 id 发号器：进程内唯一即可。
let web_reader_seq : @ref.Ref[Int] = @ref.Ref(0)

///|
/// id 的防御校验：`x-pi-moon-session` 与索引里的内核会话 id 共用一道门。
/// 值只当注册表键与索引字段，不进任何路径；这里挡脏值（穿越、控制字符、超长）。
fn web_id_ok(id : String) -> Bool {
  if id.is_empty() || id.length() > 64 || id.contains("..") {
    return false
  }
  for ch in id {
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '-' ||
      ch == '_'
    if !ok {
      return false
    }
  }
  true
}

///|
/// `x-pi-moon-session` 的值 → 注册表键；不合格返回 None（当无头处理，不 400）。
fn web_session_key(raw : String?) -> String? {
  match raw {
    None => None
    Some(value) => {
      let id = value.trim(chars=" \t\r\n").to_owned()
      if web_id_ok(id) {
        Some(id)
      } else {
        None
      }
    }
  }
}

///|
/// 请求里有没有可投递的 user 输入：文本为空且无附件块 = 空。
/// 空输入必须在认领之前 400 拦下（评审 F2）—— 认领后无人投递会把条目
/// 永久楔死在 running。这个判定被 bridge_messages 与 wbtest 共用。
fn web_user_input_empty(text : String, content : Array[@message.Content]) -> Bool {
  text.is_empty() && content.is_empty()
}

///|
/// 按 page id 找条目（调用方决定要不要持 registry_lock）。
fn web_registry_find(shared : WebShared, page_id : String) -> KernelSession? {
  for entry in shared.sessions.val {
    if entry.page_id.val == page_id {
      return Some(entry)
    }
  }
  None
}

///|
/// 索引里查 page id 的内核会话 id。
fn web_registry_lookup_binding(shared : WebShared, page_id : String) -> String? {
  for pair in shared.bindings.val {
    if pair.0 == page_id {
      return Some(pair.1)
    }
  }
  None
}

///|
/// 索引文件路径（<agent dir>/web-bindings.jsonl）。
fn web_bindings_path(root : String) -> String {
  root + "/web-bindings.jsonl"
}

///|
/// 装入索引：每行 `{"page":…,"session":…,"file":…,"at":…}`；后行覆盖前行，
/// 墓碑行（"session" 为 null / 缺失）= 解绑该 page。坏行跳过。文件没有 → 空表。
async fn web_bindings_load(root : String) -> Array[(String, String)] {
  let mut out : Array[(String, String)] = []
  let text = @sys.read_text_lossy(web_bindings_path(root)) catch {
    _ => return out
  }
  for line in text.split("\n") {
    let trimmed = line.trim(chars=" \t\r\n").to_owned()
    if trimmed.is_empty() {
      continue
    }
    let parsed = @json.parse(trimmed) catch {
      _ => continue
    }
    match parsed {
      Object(fields) => {
        let page = match fields.get("page") {
          Some(String(page)) => page
          _ => continue
        }
        let session = match fields.get("session") {
          Some(String(id)) => Some(id)
          _ => None
        }
        let kept : Array[(String, String)] = []
        for pair in out {
          if pair.0 != page {
            kept.push(pair)
          }
        }
        match session {
          Some(id) => kept.push((page, id))
          None => ()
        }
        out = kept
      }
      _ => ()
    }
  }
  out
}

///|
/// 写一条绑定（内存替换 + 文件追加一行）。索引写失败只报 stderr：内存索引仍是
/// 本次运行的真相，文件下次启动可能缺这一行（当新建，不炸）。
async fn web_bind_index(
  shared : WebShared,
  page_id : String,
  kernel_id : String,
  file : String,
) -> Unit {
  let kept : Array[(String, String)] = []
  for pair in shared.bindings.val {
    if pair.0 != page_id {
      kept.push(pair)
    }
  }
  kept.push((page_id, kernel_id))
  shared.bindings.val = kept
  match shared.session_root {
    Some(root) => {
      let line = "{\"page\":" +
        web_q(page_id) +
        ",\"session\":" +
        web_q(kernel_id) +
        ",\"file\":" +
        web_q(file) +
        ",\"at\":" +
        @sys.now().to_string() +
        "}\n"
      @sys.write_text(web_bindings_path(root), line, append=true) catch {
        err => eprintln("[session] 绑定索引写失败：" + err.to_string())
      }
    }
    None => ()
  }
}

///|
/// 写一条解绑墓碑（内存移除 + 文件追加 `"session":null`）。
async fn web_bind_tombstone(shared : WebShared, page_id : String) -> Unit {
  let kept : Array[(String, String)] = []
  for pair in shared.bindings.val {
    if pair.0 != page_id {
      kept.push(pair)
    }
  }
  shared.bindings.val = kept
  match shared.session_root {
    Some(root) => {
      let line = "{\"page\":" +
        web_q(page_id) +
        ",\"session\":null,\"at\":" +
        @sys.now().to_string() +
        "}\n"
      @sys.write_text(web_bindings_path(root), line, append=true) catch {
        err => eprintln("[session] 解绑墓碑写失败：" + err.to_string())
      }
    }
    None => ()
  }
}

///|
/// 启动预键：`-c` / `--session` 起在某个页面会话的文件上时（索引指向 0 号的
/// 文件），直接把 0 号的 page_id 预设成它，省掉首次请求的收养判断。
async fn web_prekey_zero(shared : WebShared) -> Unit {
  let zero = shared.sessions.val[0]
  if zero.page_id.val != "" {
    return
  }
  let zero_id = match zero.paths {
    Some(paths) => paths.id
    None => ""
  }
  if zero_id == "" {
    return
  }
  for pair in shared.bindings.val {
    if pair.1 == zero_id {
      zero.page_id.val = pair.0
      eprintln(
        "[session] 启动会话 " + zero_id + " 预绑页面会话 " + pair.0,
      )
      return
    }
  }
}

///|
/// 找到或造出 page_id 的条目；None = 注册表满且无空闲可淘汰（调用方 503）。
/// page_id None → 0 号条目（匿名）。建路径全程持 registry_lock。
async fn web_entry_for(shared : WebShared, page_id : String?) -> KernelSession? {
  match page_id {
    None =>
      if shared.sessions.val.is_empty() {
        None
      } else {
        Some(shared.sessions.val[0])
      }
    Some(pid) => {
      shared.registry_lock.acquire()
      let found = web_registry_find(shared, pid)
      let result : KernelSession? = match found {
        Some(entry) => {
          entry.last_used.val = @sys.now()
          Some(entry)
        }
        None => {
          // 容量：到硬上限先腾位置；腾不出 → 放弃（调用方 503）。
          while shared.sessions.val.length() >= WEB_AGENT_MAX {
            if !web_registry_evict(shared) {
              break
            }
          }
          if shared.sessions.val.length() >= WEB_AGENT_MAX {
            eprintln("[session] 页面会话 " + pid + " 被拒：内核会话数已达上限且都在忙")
            None
          } else {
            // 软目标：超过 CACHE 先淘汰一个最久未用的空闲条目（没有就算了）。
            if shared.sessions.val.length() >= WEB_AGENT_CACHE {
              let _ = web_registry_evict(shared)
            }
            web_registry_create(shared, pid)
          }
        }
      }
      shared.registry_lock.release()
      result
    }
  }
}

///|
/// 起一个条目（持 registry_lock 中调用）：收养 0 号 → 盘装 → 新建，三选一。
/// factory.create 抛错时返回 None（调用方 503），注册表不留半成品。
async fn web_registry_create(shared : WebShared, page_id : String) -> KernelSession? {
  let zero = shared.sessions.val[0]
  let zero_id = match zero.paths {
    Some(paths) => paths.id
    None => ""
  }
  let indexed = web_registry_lookup_binding(shared, page_id)
  let indexed_here = match indexed {
    Some(id) => id == zero_id && zero_id != ""
    None => false
  }
  // ① 收养：0 号还匿名，且（索引里没有这条 page 的其它绑定 + 内核没说过话），
  // 或索引本来就指向 0 号的文件（-c 起在页面会话上，预键未命中时的兑底）。
  // 索引已有绑定的页面不能收养全新的 0 号 —— 那会丢掉它的历史，必须走盘装。
  let adoptable = zero.page_id.val == "" &&
    ((indexed is None && zero.agent.state.messages.is_empty()) || indexed_here)
  if adoptable {
    zero.page_id.val = page_id
    zero.last_used.val = @sys.now()
    if indexed is None {
      match zero.paths {
        Some(paths) => web_bind_index(shared, page_id, paths.id, paths.file)
        None => web_bind_index(shared, page_id, zero_id, "")
      }
    }
    eprintln("[session] 页面会话 " + page_id + " → 收养启动会话 " + zero_id)
    return Some(zero)
  }
  // ② 盘装：索引命中且文件还在。失败（文件没了 / 坏行 / id 不合格）当新建。
  let from_disk = match (shared.session_root, indexed) {
    (Some(root), Some(kernel_id)) => web_load_bound(root, zero.agent.state.cwd, kernel_id)
    _ => None
  }
  let (paths, data, writer) = match from_disk {
    Some((paths, loaded)) => {
      let restored = @session.SessionWriter::restored(paths.file, loaded)
      eprintln("[session] 页面会话 " + page_id + " → 从盘装回 " + paths.file)
      (Some(paths), Some(web_restore_data(loaded, shared.seed_data)), Some(restored))
    }
    None => {
      // ③ 新建（#37）：新文件对 + 新 Agent。新 Agent 本来就是空的，不需要
      // ConversationReset。--no-session 时只造内存游标句柄，不落盘。
      let now = @sys.now()
      let paths : @session.SessionPaths? = match shared.session_root {
        Some(root) => {
          let paths = @session.new_session_paths(root, zero.agent.state.cwd, now)
          eprintln("[session] 页面会话 " + page_id + " → 新内核会话 " + paths.file)
          Some(paths)
        }
        None => None
      }
      let writer : @session.SessionWriter? = Some(
        match paths {
          Some(paths) =>
            @session.SessionWriter::new(paths.file, paths.id)
          None => @session.SessionWriter::new("", @session.new_session_id(now))
        },
      )
      web_bind_index(
        shared,
        page_id,
        match paths {
          Some(paths) => paths.id
          None =>
            match writer {
              Some(writer) => writer.session_id
              None => ""
            }
        },
        match paths {
          Some(paths) => paths.file
          None => ""
        },
      )
      (paths, None, writer)
    }
  }
  let abort = @ref.Ref(false)
  // unattended 与 abort 同一同源规则：工厂 hooks 读的必须是条目上的这份。
  let unattended = @ref.Ref(false)
  let session_id = match paths {
    Some(paths) => paths.id
    None =>
      match writer {
        Some(writer) => writer.session_id
        None => "s-" + @sys.now().to_string()
      }
  }
  let agent = (shared.factory.create)(
    session_id,
    data,
    abort,
    unattended,
    match paths {
      Some(paths) => paths.file
      None => ""
    },
  ) catch {
    err => {
      eprintln(
        "[session] 页面会话 " + page_id + " 造内核会话失败：" + err.to_string(),
      )
      return None
    }
  }
  let entry : KernelSession = {
    page_id: @ref.Ref(page_id),
    paths,
    writer: @ref.Ref(writer),
    agent,
    abort,
    unattended,
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    readers: @ref.Ref([]),
    dirty: @ref.Ref(false),
    persisting: @ref.Ref(false),
    running: @ref.Ref(false),
    last_used: @ref.Ref(@sys.now()),
  }
  web_attach_observer(entry)
  web_persist_entry(entry)
  shared.sessions.val.push(entry)
  Some(entry)
}

///|
/// 索引命中后的盘装：内核 id 过校验 → resolve_session_paths → load_session。
/// 集成说明：旧签名的 trace_path 参数随独立轨迹层级消失 —— 会话文件本身就是
/// 原 trace JSONL（含轨迹记录），一把装回，不再有 traces/ 同名文件可指。
/// 失败返回 None。
async fn web_load_bound(
  root : String,
  cwd : String,
  kernel_id : String,
) -> (@session.SessionPaths, @session.LoadedSession)? {
  if !web_id_ok(kernel_id) {
    return None
  }
  let paths = @session.resolve_session_paths(root, cwd, kernel_id) catch {
    _ => return None
  }
  let loaded = @session.load_session(paths.file, kernel_id) catch {
    _ => None
  }
  match loaded {
    Some(loaded) => Some((paths, loaded))
    None => None
  }
}

///|
/// 装载段缺什么就用启动 Agent 的那份兜底（prompt / tools / model）；
/// 消息与轨迹以盘上为准。
fn web_restore_data(
  loaded : @session.LoadedSession,
  seed : @action.SessionRestoredData,
) -> @action.SessionRestoredData {
  let prompt = match loaded.prompt {
    Some(prompt) => prompt
    None => seed.prompt
  }
  let tools = match loaded.tools {
    Some(tools) => tools
    None =>
      match loaded.prompt {
        Some(head) => head.tools
        None => seed.tools
      }
  }
  let model = match loaded.model {
    Some(model) => model
    None => seed.model
  }
  {
    prompt,
    tools,
    model,
    messages: loaded.messages,
    trace: loaded.trace,
    persisted_seq: loaded.persisted_seq,
    usage: loaded.usage,
  }
}

///|
/// 从 state 快照拼 SessionRestoredData（预算回收 / seed_data 用）。
/// persisted_seq 由调用方给（写游标里记着已经 add 过的最大节点序号）。
fn web_saved_data(
  state : @state.AgentState,
  persisted_seq : Int32,
) -> @action.SessionRestoredData {
  {
    prompt: {
      system_prompt: state.prompt.system_prompt,
      tools: match state.prompt.head_tools {
        Some(tools) => tools
        None => state.prompt.tools
      },
    },
    tools: state.prompt.tools,
    model: {
      provider: state.model.provider,
      model_id: state.model.model_id,
      thinking_level: state.model.thinking_level,
      reasoning: state.model.reasoning,
      capabilities: state.model.capabilities,
      context_window: state.model.context_window,
    },
    messages: state.messages.copy(),
    trace: state.trace,
    persisted_seq,
    // 预算回收走的是活 state 快照，不是文件。
    usage: state.session_usage,
  }
}

///|
/// 写游标里的轨迹侧游标（没有文件 → 0）。
fn writer_seq(writer : @session.SessionWriter?) -> Int32 {
  match writer {
    Some(writer) => writer.node_cursor
    None => 0
  }
}

///|
/// 认领：宣布「这个条目马上要起回合」。一个 Agent 同一时刻只允许一个 run()；
/// running 的 check-and-set 之间没有 await，协作式单线程下原子。
/// 认领必须紧跟在 web_entry_for 返回之后（任何挂起点之前），否则条目可能在
/// 挂起期间被淘汰移出注册表。忙时排队路径不认领（已经在跑）。
fn web_turn_claim(entry : KernelSession) -> Bool {
  if entry.running.val {
    return false
  }
  entry.running.val = true
  true
}

///|
/// 投递驱动任务（只由认领成功者调一次）。任务结束时 running 复位（异常路径也要）。
///
/// 任务体整体 allow_failure=true 且有 try/catch：驱动任务里的异常（如预算耗尽）
/// 绝不能上抛 —— 任务组是结构化并发，一个子任务抛错会整组取消、杀掉 Web 服务。
fn web_turn_spawn(shared : WebShared, entry : KernelSession) -> Unit {
  (shared.spawn)(async fn() {
    try {
      while entry.agent.pending() {
        try {
          entry.agent.run()
        } catch {
          err => {
            // 预算耗尽（Agent.budget = 100000）或环境错误：换一个 Agent 从当前
            // 状态续命，循环继续驱动新 Agent（回收窗口排队的输入不丢）。
            eprintln(
              "[session] 页面会话 " +
              entry.page_id.val +
              " 内核异常：" +
              err.to_string(),
            )
            web_recycle_agent(shared, entry)
          }
        }
        // 自动压缩检查点（R6-m2 集成）：run() 返回 = 环完全停下来（队列空 +
        // effect 空），与 CLI 的 agent.send() 返回同一时机，是唯一安全的压缩
        // 发起点。压缩若入队新动作，while 的 pending() 复查会再跑一轮。
        maybe_auto_compact(entry.agent, shared.compaction_enabled)
      }
    } catch {
      err =>
        eprintln(
          "[session] 页面会话 " +
          entry.page_id.val +
          " 驱动任务退出：" +
          err.to_string(),
        )
    }
    entry.running.val = false
  })
}

///|
/// 预算回收：用当前 state 的快照经工厂造一个新 Agent（SessionRestored），旧的丢弃。
/// 不重放未归约的 action：当前回合的尾巴可能丢，但状态一致、文件不乱。
/// 老 Agent 队列里排着的输入（回收窗口内到达的请求）搬到新 Agent，防丢消息。
async fn web_recycle_agent(shared : WebShared, entry : KernelSession) -> Unit {
  let old = entry.agent
  let snapshot = old.state
  let agent = (shared.factory.create)(
    snapshot.session_id,
    Some(web_saved_data(snapshot, writer_seq(entry.writer.val))),
    entry.abort,
    entry.unattended,
    snapshot.session_path,
  )
  let carried : Array[@action.AgentAction] = []
  let mut i = old.head
  while i < old.queue.length() {
    carried.push(old.queue[i])
    i = i + 1
  }
  for action in carried {
    agent.enqueue(action)
  }
  entry.agent = agent
  web_attach_observer(entry)
  eprintln("[session] 页面会话 " + entry.page_id.val + " 预算回收，已换新内核 Agent")
}

///|
/// 一个条目的落盘：flush + enqueue(SessionPersisted)（集成改名，语义同旧
/// TracePersisted：只推进持久化游标）。不用 agent.send —— 驱动任务
/// 可能正在 effect 里 await，send 会把 deferred 里的 effect 拉起来并发跑
/// （provider/effect.mbt 的 on_tick 注释）。失败只报 stderr，游标留在旧 writer，
/// 下个周期重试（现有策略）。
async fn web_persist_entry(entry : KernelSession) -> Unit {
  if entry.paths is None {
    return
  }
  match entry.writer.val {
    None => ()
    Some(writer) =>
      try {
        let (next, cursor) = writer.flush(entry.agent.state)
        entry.writer.val = Some(next)
        entry.agent.enqueue(@action.SessionPersisted(cursor))
      } catch {
        err => eprintln("[session] 会话落盘失败：" + err.to_string())
      }
  }
}

///|
/// 裁剪事件日志：丢掉所有读者都已读过的前缀（无读者 → 全丢）。
/// janitor 每周期对每个条目调一次；内存上界 = 未读事件数。
fn web_trim_events(entry : KernelSession) -> Unit {
  let last = entry.base.val + entry.events.val.length()
  let mut floor = last
  for reader in entry.readers.val {
    if reader.1.val < floor {
      floor = reader.1.val
    }
  }
  if floor > entry.base.val {
    let drop = floor - entry.base.val
    entry.events.val = entry.events.val[drop:].to_owned()
    entry.base.val = floor
  }
}

///|
/// observer（同步上下文）攒下的 stderr 通知：observer 里不能 await，
/// 由 janitor 每周期取出来打。协作式单线程，push / 清空无竞态。
let web_notices : @ref.Ref[Array[String]] = @ref.Ref([])

///|
/// 每个条目自己的 observer：日志追加 + 脏标记 + 中断复位 + 无读者时清日志。
/// 工厂造 Agent 时不设 observer —— 这里是唯一挂 observer 的地方（回调可重挂）。
fn web_attach_observer(entry : KernelSession) -> Unit {
  entry.agent.observe(action => {
    entry.events.val.push(action)
    match action {
      @action.UserMessage(_) => {
        // 新回合开工：上一轮的中断标志清掉，否则 provider 一进来就自我掐断。
        entry.abort.val = false
        // 自主收尾标志按当时的读者重估（谁在开工时看着，谁就算有人看）。
        entry.unattended.val = entry.readers.val.is_empty()
        entry.dirty.val = true
      }
      @action.QueueDelivered(input) =>
        // FollowUp 开工只发 QueueDelivered（内联开回合，不发 UserMessage /
        // TurnStart），所以这里同样按当时读者重估；Steer 是回合内投递，
        // 不重估。
        if input.kind == @common.FollowUp {
          entry.unattended.val = entry.readers.val.is_empty()
        }
      @action.TurnEnd => {
        entry.unattended.val = false
        entry.dirty.val = true
      }
      @action.ToolResult(_)
      | @action.CompactDone(_)
      | @action.ConversationReset(_) => entry.dirty.val = true
      _ => ()
    }
    if action is @action.TurnEnd && entry.readers.val.is_empty() {
      // 没人在看（页面已停 / 已断）：日志没人会读，整段丢掉；打一行让人知道
      // 后台回合收尾了 —— observer 里不能 await（同步回调），通知攒进
      // web_notices 由 janitor 打到 stderr。
      web_notices.val.push(
        "[session] 页面会话 " + entry.page_id.val + " 回合在后台结束",
      )
      entry.base.val = entry.base.val + entry.events.val.length()
      entry.events.val = []
    }
  })
}

///|
/// 腾一个位置：只考虑 running == false 且非 0 号的条目，挑 last_used 最小的；
/// 先最后落一次盘再移除（文件保留）。返回是否腾出。持 registry_lock 中调用。
async fn web_registry_evict(shared : WebShared) -> Bool {
  let mut victim = -1
  for i in 0..<shared.sessions.val.length() {
    if i == 0 {
      // 0 号永不淘汰：它是 cwd / seed_data 的来源，也是无头请求的落点。
      continue
    }
    let entry = shared.sessions.val[i]
    if entry.running.val {
      continue
    }
    if victim < 0 || entry.last_used.val < shared.sessions.val[victim].last_used.val {
      victim = i
    }
  }
  if victim < 0 {
    return false
  }
  let entry = shared.sessions.val[victim]
  entry.persisting.val = true
  entry.dirty.val = false
  web_persist_entry(entry)
  entry.persisting.val = false
  let kept : Array[KernelSession] = []
  for j in 0..<shared.sessions.val.length() {
    if j != victim {
      kept.push(shared.sessions.val[j])
    }
  }
  shared.sessions.val = kept
  eprintln(
    "[session] 页面会话 " +
    entry.page_id.val +
    " → 淘汰出内存（文件保留）",
  )
  true
}

///|
/// 宿主锁包装：acquire → 跑 f → release（f 抛错也 release）。
/// 扩展宿主 / 远程宿主的行协议一次只有一条在途（core/rpc/rpc.mbt 硬约束），
/// 多 Agent 并发调用会互相吃掉响应而永久挂起，所以每一次调用都必须过这把锁。
async fn[X] web_serial(lock : @async.Mutex, f : async () -> X raise) -> X raise {
  lock.acquire()
  // 成功与抛错路径都要 release（defer 两路都跑；抛错时锁照放，错误继续上抛）。
  defer lock.release()
  f()
}

///|
/// 解绑（删会话的服务端部分）：忙 → false（调用方 409）；闲 → 持锁最后落盘、
/// 移出注册表（0 号只清 page_id，条目保留）、索引写墓碑。文件对不删：
/// `pi-moon --session <内核 id>` 仍可恢复。
async fn web_unbind_entry(shared : WebShared, page_id : String) -> Bool {
  shared.registry_lock.acquire()
  let found = web_registry_find(shared, page_id)
  let result = match found {
    None => {
      // 条目已被 LRU 淘汰（或重启后未再触碰）：内存里没有，但索引可能还留着
      // 绑定 —— 不补墓碑就永久泄漏（评审 F4）。幂等：本来就没绑过就什么都不写。
      match web_registry_lookup_binding(shared, page_id) {
        Some(_) => {
          web_bind_tombstone(shared, page_id)
          eprintln("[session] 页面会话 " + page_id + " → 已解绑（条目已淘汰，补写墓碑）")
        }
        None => ()
      }
      true
    }
    Some(entry) =>
      if entry.running.val {
        false
      } else {
        entry.persisting.val = true
        entry.dirty.val = false
        web_persist_entry(entry)
        entry.persisting.val = false
        let zero = shared.sessions.val[0]
        let mut victim = -1
        for i in 0..<shared.sessions.val.length() {
          if shared.sessions.val[i].page_id.val == page_id {
            victim = i
          }
        }
        if victim == 0 {
          zero.page_id.val = ""
        } else if victim > 0 {
          let kept : Array[KernelSession] = []
          for j in 0..<shared.sessions.val.length() {
            if j != victim {
              kept.push(shared.sessions.val[j])
            }
          }
          shared.sessions.val = kept
        }
        web_bind_tombstone(shared, page_id)
        eprintln("[session] 页面会话 " + page_id + " → 已解绑（文件保留）")
        true
      }
  }
  shared.registry_lock.release()
  result
}

///|
/// /api/abort 定向：只中断该页面会话在跑的回合。不在跑 → no-op（幂等）。
async fn web_abort_entry(shared : WebShared, page_id : String) -> Unit {
  match web_registry_find(shared, page_id) {
    Some(entry) =>
      if entry.running.val {
        entry.abort.val = true
        entry.agent.enqueue(@action.AbortRequest)
        eprintln("[session] 页面会话 " + page_id + " → 中断请求")
      }
    None => ()
  }
}

///|
/// /api/abort 无头兜底：中断全部在跑的条目（脚本入口，与旧单 Agent 语义对齐）。
async fn web_abort_all(shared : WebShared) -> Unit {
  for entry in shared.sessions.val {
    if entry.running.val {
      entry.abort.val = true
      entry.agent.enqueue(@action.AbortRequest)
    }
  }
}

///|
/// GET /models 的 default：该页面会话绑定的内核会话当前模型；没绑过 → 0 号的。
/// 只查不建：模型清单不该有建条目的副作用。
fn web_default_model(shared : WebShared, session_header : String?) -> String {
  match web_session_key(session_header) {
    Some(pid) =>
      match web_registry_find(shared, pid) {
        Some(entry) => entry.agent.state.model_id
        None => shared.sessions.val[0].agent.state.model_id
      }
    None => shared.sessions.val[0].agent.state.model_id
  }
}

///|
/// GET /api/skills 的响应体：启动时装载的技能清单（阶段 2 页面「+」菜单
/// 「插入技能」的列表源）。只读，字段 name / description /
/// disable_model_invocation，不暴露路径；排序 = 装载顺序。纯函数放本文件
/// （js+native 共编），wbtest 直测。
fn web_skills_json(skills : Array[@context.Skill]) -> String {
  let buf = StringBuilder()
  buf.write_string("[")
  for i, skill in skills {
    if i > 0 {
      buf.write_string(",")
    }
    buf.write_string("{\"name\":")
    buf.write_string(web_q(skill.name))
    buf.write_string(",\"description\":")
    buf.write_string(web_q(skill.description))
    buf.write_string(",\"disable_model_invocation\":")
    buf.write_string(if skill.disable_model_invocation {
      "true"
    } else {
      "false"
    })
    buf.write_string("}")
  }
  buf.write_string("]")
  buf.to_string()
}

///|
/// 登记一个 SSE 读者：游标 = 登记时的绝对队尾。
fn web_reader_add(entry : KernelSession, cursor : @ref.Ref[Int]) -> Int {
  let id = web_reader_seq.val + 1
  web_reader_seq.val = id
  entry.readers.val.push((id, cursor))
  id
}

///|
/// 摘除读者（正常收尾与连接断开都要走）。摘掉最后一个读者且回合仍在跑 →
/// 本回合已无人看，置自主收尾标志（粘到回合结束；中途再挂读者不清 ——
/// 那是排队请求的读者，当前回合的问题仍无人能答）。
fn web_reader_release(entry : KernelSession, id : Int) -> Unit {
  let kept : Array[(Int, @ref.Ref[Int])] = []
  for reader in entry.readers.val {
    if reader.0 != id {
      kept.push(reader)
    }
  }
  entry.readers.val = kept
  if kept.is_empty() && entry.running.val {
    entry.unattended.val = true
  }
}

///|
/// 投递一段输入（claim 已由调用方提前完成 —— 必须紧跟 web_entry_for、先于任何
/// 挂起点，防淘汰）。认领成功 → UserMessage 并由我们 spawn 驱动；没认领到
/// （有回合在跑）→ QueueInput(FollowUp) 排队，读者随后跳过上一回合的剩余事件。
/// 返回是否排队。
///
/// 判据用 claim 而不是相位：认领成功 ⇒ 相位 Idle（没有驱动就没有在飞回合），
/// 所以两种判据在正常路径等价；但在「驱动任务刚 spawn 还没开跑」与「预算回收
/// 换 Agent」的窗口里相位仍是 Idle，按相位会误判成「不排队」——那条消息会插到
/// 在跑回合前面、被别人的读者当成自己的回答。按 claim 判就没有这个窗口。
async fn web_dispatch_claimed(
  shared : WebShared,
  entry : KernelSession,
  claimed : Bool,
  text : String,
  content : Array[@message.Content],
) -> Bool {
  let agent = entry.agent
  let queued = !claimed
  if queued {
    agent.enqueue(@action.QueueInput({ text, content, kind: @common.FollowUp }))
    eprintln("[session] 页面会话 " + entry.page_id.val + "：上一回合仍在后台，本条排队")
  } else {
    entry.abort.val = false
    agent.enqueue(@action.UserMessage({ text, content, }))
  }
  if claimed {
    web_turn_spawn(shared, entry)
  }
  queued
}

///|
/// json 字符串转义。
fn web_escape(text : String) -> String {
  let buf = StringBuilder()
  for ch in text {
    match ch {
      '"' => buf.write_string("\\\"")
      '\\' => buf.write_string("\\\\")
      '\n' => buf.write_string("\\n")
      '\t' => buf.write_string("\\t")
      '\r' => ()
      c =>
        if c < '\u{0020}' {
          buf.write_string("\\u{")
          buf.write_string(c.to_int().to_string())
          buf.write_string("}")
        } else {
          buf.write_char(c)
        }
    }
  }
  buf.to_string()
}

///|
/// json 字符串字面量（带引号）。
fn web_q(text : String) -> String {
  "\"" + web_escape(text) + "\""
}

///|
/// json 转义入口（桥内统一走这个名字，见本文件 web_q）。
fn bridge_q(text : String) -> String {
  web_q(text)
}
