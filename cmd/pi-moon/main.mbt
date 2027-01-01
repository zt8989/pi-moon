// pi-moon 的命令行入口。
//
// v0.6：provider / 工具 / 会话 / 压缩都是真的 —— pi 配置 → OpenAI 兼容流式接口；
// 八个内置工具按 pi 的 `defaultTools` 语义开关；会话以 JSONL 落盘，用 `-s` / `-c`
// 恢复，`-i` 进多轮 REPL；`/compact` 或超阈值时把老对话换成一段摘要。

///|
let usage : String = "pi-moon — Elm architecture agent core in MoonBit\n" +
  "\n" +
  "用法:\n" +
  "  pi-moon                      Web UI（浏览器打开提示的地址；默认落盘，可 -c 恢复）\n" +  "  pi-moon -p \"你的问题\"        跑一条就退出\n" +
  "  pi-moon session get [--session <file|id>] [--jsonpath '<expr>']\n" +
  "                             会话 JSONL → 带 ref 的 transcript（中间态）；\n" +
  "                             --jsonpath 对整份 transcript 求值，输出命中节点数组（0 个 → []）\n" +
  "  pi-moon session patch [--session <file|id>] --json '<patch>'\n" +
  "                             追加投影（append-only）改会话，先校验完整性\n" +
  "                             （省略 --session 时读环境变量 PI_MOON_SESSION）\n" +
  "  pi-moon --list-models          看 pi 配置里有什么 provider / model\n" +
  "  echo \"问题\" | pi-moon          从 stdin 读 prompt（不起 Web UI）\n" +
  "\n" +
  "选项:\n" +
  "  -p, --prompt <text>      用户消息；省略时：起 Web UI，管道读 stdin\n" +  "  -P, --provider <name>    覆盖 settings.json 的 defaultProvider\n" +
  "  -m, --model <id>         覆盖 settings.json 的 defaultModel\n" +
  "      --api-key <key>      覆盖 models.json / auth.json / 环境变量\n" +
  "      --thinking <level>   off | minimal | low | medium | high | xhigh | max\n" +
  "      --agent-dir <dir>    pi-moon 配置目录（默认 PI_MOON_AGENT_DIR /\n" +
  "                             PI_CODING_AGENT_DIR 或 ~/.pi-moon/agent）\n" +
  "      --max-tokens <n>     请求里的 max_tokens（默认取模型目录里的 maxTokens）\n" +
  "      --temperature <f>    采样温度\n" +
  "      --idle-timeout <s>   流上多久没有任何模型事件算超时（秒，可小数；默认 120；心跳/空包不续命）\n" +
  "      --max-call-time <s>  单次 LLM 调用总时长硬顶（秒，可小数；0 = 不限，默认 0；按每次尝试计）\n" +
  "      --show-thinking      把思考增量打到 stderr\n" +
  "  -t, --tools <list>       替换默认工具选择（逗号分隔，例如 read,grep,ls）\n" +
  "  -xt, --exclude-tools <list>  从选择里去掉几个工具（逗号分隔）\n" +
  "      --no-tools           关闭全部工具（内置 + 扩展）\n" +
  "      --ext <all|none|名单>  装载扩展（默认不装载）：all = 全部；a,b = 只装这几个\n" +
  "                           （名字 = 文件去后缀 / 目录名 / 包名:相对路径；\n" +
  "                           --no-tools 只是不向模型声明工具，已装载扩展的钩子照常）\n" +
  "      --remote-tools <host:port>\n" +
  "                           远程工具宿主：注册表声明的内置工具交给它执行\n" +
  "                           （路由链：扩展 → 远程 → 本地；等价环境变量\n" +
  "                           PI_MOON_REMOTE_TOOLS）\n" +
  "      --skill <path>       额外的技能文件或目录（可重复；默认扫\n" +
  "                             ~/.pi-moon/agent/skills、~/.pi/agent/skills（pi 兼容）\n" +
  "                             与 <cwd>/.pi/skills）\n" +
  "      --show-tool-progress 把工具输出（取最后一行）实时打到 stderr\n" +
  "  -s, --session <file|id>  会话文件路径或会话 id（存在则恢复，否则新建）\n" +
  "  -c, --continue           恢复 sessions 目录里最新的会话\n" +
  "      --no-session         不落盘 / 不恢复\n" +
  "  -i, --interactive        Web UI（默认交互模式；浏览器打开提示的地址）\n" +
  "                             工具与扩展开关用启动参数 -t / -xt / --no-tools / --ext\n" +  "      --no-trace           不打印轨迹树\n" +
  "  -h, --help               显示这段文字"

///|
/// CLI 自己的参数错误。不借 argparse 是为了与 pi 的 `-P` / `-m` 完全对齐。
pub suberror CliError {
  MissingValue(flag~ : String)
  UnknownFlag(flag~ : String)
  BadNumber(value~ : String)
  /// `--ext` 的值不是 all / none / 非空名单。
  BadExt(value~ : String)
  /// `--idle-timeout` / `--max-call-time` 不是正数秒（可小数）。
  BadTimeout(flag~ : String, value~ : String)
}

///|
pub fn CliError::to_string(self : CliError) -> String {
  match self {
    MissingValue(flag~) => "missing value for " + flag
    UnknownFlag(flag~) => "unknown flag: " + flag
    BadNumber(value~) => "not a number: " + value
    BadExt(value~) => "--ext 的值不对：" + value + "（写 all、none 或逗号分隔的扩展名）"
    BadTimeout(flag~, value~) =>
      flag + " 必须是正数秒（可小数），收到：" + value
  }
}

///|
struct CliArgs {
  mut prompt : String?
  mut provider : String?
  mut model : String?
  mut api_key : String?
  mut thinking : String?
  mut agent_dir : String?
  mut max_tokens : Int32?
  mut temperature : Double?
  mut idle_timeout_ms : Int32
  /// `--max-call-time`：单次调用总时长硬顶，0 = 不限（#59）。
  mut max_call_time_ms : Int32
  mut tools : String?
  mut exclude_tools : String?
  /// `--skill` 给的额外技能文件 / 目录（可重复）。
  skill_paths : Array[String]
  mut no_tools : Bool
  /// `--ext`：装载哪些扩展。缺省 None = 不装载（不发现、不起宿主）。
  mut ext : @ext.ExtSelection
  /// `--remote-tools <host:port>`：内置工具交给远程宿主执行。
  mut remote_tools : String?
  mut show_tool_progress : Bool
  mut session : String?
  mut continue_session : Bool
  mut no_session : Bool
  mut interactive : Bool
  mut list_models : Bool
  mut show_thinking : Bool
  mut no_trace : Bool
  mut help : Bool
}

///|
fn default_args() -> CliArgs {
  {
    prompt: None,
    provider: None,
    model: None,
    api_key: None,
    thinking: None,
    agent_dir: None,
    max_tokens: None,
    temperature: None,
    idle_timeout_ms: 120000,
    max_call_time_ms: 0,
    tools: None,
    exclude_tools: None,
    skill_paths: [],
    no_tools: false,
    ext: @ext.ExtSelection::None,
    remote_tools: None,
    show_tool_progress: false,
    session: None,
    continue_session: false,
    no_session: false,
    interactive: false,
    list_models: false,
    show_thinking: false,
    no_trace: false,
    help: false,
  }
}

///|
/// 用 JSON 的数字解析（核心库没有公开的 strconv）。
fn parse_number(value : String) -> Double raise CliError {
  let json = @json.parse(value) catch { _ => raise BadNumber(value~) }
  match json {
    Number(n, ..) => n
    _ => raise BadNumber(value~)
  }
}

///|
fn parse_int(value : String) -> Int32 raise CliError {
  parse_number(value).to_int()
}

///|
/// 秒（可小数）→ 毫秒。B1：CLI 单位从毫秒改为秒（owner 在 #59 拍板），
/// `--idle-timeout 1.5` 这类小数不能被 parse_int 截成 1。库内部仍是毫秒。
/// idle 必须大于 0（0 等于关掉超时）；max-call-time 允许 0（= 不限）。
fn parse_seconds_ms(
  flag : String,
  value : String,
  allow_zero~ : Bool,
) -> Int32 raise CliError {
  let seconds = parse_double(value)
  if seconds < 0.0 || (seconds == 0.0 && !allow_zero) {
    raise BadTimeout(flag~, value~)
  }
  let ms = (seconds * 1000.0).to_int()
  if ms < 1 && !allow_zero {
    // 0.0001s → 0ms：等于关掉超时，拒。
    raise BadTimeout(flag~, value~)
  }
  ms
}

///|
fn parse_double(value : String) -> Double raise CliError {
  parse_number(value)
}

///|
/// 取一个带值选项的值：`--flag value` 或 `--flag=value`。
fn option_value(
  argv : Array[String],
  index : Int32,
  inline : String?,
  flag : String,
) -> (String, Int32) raise CliError {
  match inline {
    Some(value) => (value, index)
    None => {
      let next = index + 1
      if next >= argv.length() {
        raise MissingValue(flag~)
      }
      (argv[next], next)
    }
  }
}

///|
/// 手写解析（参数不多，且需要与 pi 的 `-P` / `-m` 对齐）。
fn parse_args(argv : Array[String]) -> CliArgs raise CliError {
  let args = default_args()
  // 默认交互 = Web UI：没给 -p 且 stdin / stdout 都是终端。管道输入走
  // headless（stdin 整段当 prompt），与 pi 的判定一致。
  if !@sys.stdin_is_tty() || !@sys.stdout_is_tty() {
    args.interactive = false
  } else {
    args.interactive = true
  }
  let mut index = 0
  while index < argv.length() {
    let arg = argv[index]
    let (flag, inline) = match arg.find("=") {
      Some(at) => (arg[:at].to_owned(), Some(arg[at + 1:].to_owned()))
      None => (arg, None)
    }
    match flag {
      "-h" | "--help" => args.help = true
      "--list-models" => args.list_models = true
      "--show-thinking" => args.show_thinking = true
      "--no-trace" => args.no_trace = true
      "-p" | "--prompt" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.prompt = Some(value)
        index = next
      }
      "-P" | "--provider" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.provider = Some(value)
        index = next
      }
      "-m" | "--model" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.model = Some(value)
        index = next
      }
      "--api-key" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.api_key = Some(value)
        index = next
      }
      "--thinking" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.thinking = Some(value)
        index = next
      }
      "--agent-dir" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.agent_dir = Some(value)
        index = next
      }
      "--max-tokens" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.max_tokens = Some(parse_int(value))
        index = next
      }
      "--temperature" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.temperature = Some(parse_double(value))
        index = next
      }
      "--idle-timeout" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.idle_timeout_ms = parse_seconds_ms(flag, value, allow_zero=false)
        index = next
      }
      "--max-call-time" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.max_call_time_ms = parse_seconds_ms(flag, value, allow_zero=true)
        index = next
      }
      "-t" | "--tools" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.tools = Some(value)
        index = next
      }
      "-xt" | "--exclude-tools" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.exclude_tools = Some(value)
        index = next
      }
      "--no-tools" => args.no_tools = true
      "--ext" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.ext = match @ext.ExtSelection::parse(value) {
          Ok(selection) => selection
          Err(_) => raise BadExt(value~)
        }
        index = next
      }
      "--remote-tools" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.remote_tools = Some(value)
        index = next
      }
      "--skill" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.skill_paths.push(value)
        index = next
      }
      "--show-tool-progress" => args.show_tool_progress = true
      "-s" | "--session" => {
        let (value, next) = option_value(argv, index, inline, flag)
        args.session = Some(value)
        index = next
      }
      "-c" | "--continue" => args.continue_session = true
      "--no-session" => args.no_session = true
      "-i" | "--interactive" => args.interactive = true
      _ => raise UnknownFlag(flag~)
    }
    index = index + 1
  }
  // 显式给了 -p（或 --no-session 等 headless 语义）就不进 Web UI。
  if args.prompt is Some(_) {
    args.interactive = false
  }
  args
}

///|
/// system prompt：与 pi 同形 —— 交代工作目录、列出**当前开启**的工具，再附上
/// 工具自己的使用提示（pi 的 `promptSnippet` / `promptGuidelines`）；
/// 末尾拼上项目上下文（AGENTS.md 一族）与技能清单两个段。
///
/// 技能清单只列「名字 + 描述 + 文件位置」，正文不进 prompt：任务对上号时模型
/// 自己用 read 去读。开不了任何读文件工具时清单也照发 —— 反正工具表是动的，
/// 这条会话中途开了 read 就能用。
fn build_system_prompt(
  cwd : String,
  tool_names : Array[String],
  ext_tools : Array[@action.PromptToolDefinition],
  context_files : Array[@context.ContextFile],
  skills : Array[@context.Skill],
) -> String {
  let lines : Array[String] = [
    "You are pi-moon, a concise coding assistant running in a terminal.",
    "Answer in the user's language.",
    "",
    "Current working directory: " + cwd,
  ]
  if !tool_names.is_empty() || !ext_tools.is_empty() {
    lines.push("")
    lines.push("Available tools:")
    for name in tool_names {
      match @tools.prompt_snippet(name) {
        Some(snippet) => lines.push("- " + name + ": " + snippet)
        None => ()
      }
    }
    // 扩展工具没有内置的 snippet：描述来自 `registerTool` 自己。
    for definition in ext_tools {
      lines.push("- " + definition.name + ": " + first_line(definition.description))
    }
    let guidelines : Array[String] = []
    for name in tool_names {
      for guideline in @tools.prompt_guidelines(name) {
        guidelines.push("- " + guideline)
      }
    }
    if !guidelines.is_empty() {
      lines.push("")
      lines.push("Tool guidelines:")
      for guideline in guidelines {
        lines.push(guideline)
      }
    }
  }
  if !context_files.is_empty() {
    lines.push("")
    lines.push(@context.render_project_context(context_files))
  }
  // pi 的口径：read 优先，没有 read 就用 bash（能用 shell 读文件）。
  let read_tool = if tool_names.contains("read") {
    "read"
  } else if tool_names.contains("bash") {
    "bash"
  } else {
    ""
  }
  let skills_prompt = @context.render_skills_prompt(skills, read_tool)
  if !skills_prompt.is_empty() {
    lines.push("")
    lines.push(skills_prompt)
  }
  lines.join("\n")
}

///|
/// 内置定义 + 扩展工具。
///
/// **已装载**的扩展工具默认进声明（与 pi 一致，扩展自己把工具挂上去）：
/// 只有启动时的 `--no-tools` / `--exclude-tools` 能把它们去掉；`/tools <list>`
/// 换的是内置那一份，扩展工具照旧在。扩展本身默认不装载，见 `--ext`。
fn with_ext_tools(
  definitions : Array[@action.PromptToolDefinition],
  ext_tools : Array[@action.PromptToolDefinition],
) -> Array[@action.PromptToolDefinition] {
  for definition in ext_tools {
    definitions.push(definition)
  }
  definitions
}

///|
/// 声明清单里内置 / 扩展名册 / 远程名册都不认的名字，剔除。
fn drop_unexecutable(
  tools : Array[@action.PromptToolDefinition],
  ext_runtime : @ext.ExtRuntime,
  remote : @rtools.RemoteTools?,
) -> (Array[@action.PromptToolDefinition], Array[String]) {
  let kept : Array[@action.PromptToolDefinition] = []
  let dropped : Array[String] = []
  for definition in tools {
    let executable = @tools.is_builtin_tool(definition.name) ||
      ext_runtime.owns(definition.name) ||
      (match remote {
        Some(session) => session.owns(definition.name)
        None => false
      })
    if executable {
      kept.push(definition)
    } else {
      dropped.push(definition.name)
    }
  }
  (kept, dropped)
}

///|
/// 描述的首行（system prompt 里只放一行）。
fn first_line(text : String) -> String {
  match text.find("\n") {
    Some(index) => text[:index].trim().to_owned()
    None => text.trim().to_owned()
  }
}

///|
/// 一回合的事件载荷（字段名照 pi；内核没有的 `message` / `toolResults` 不编）。
fn turn_payload(kind : String, turn_index : Int32) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["type"] = Json::string(kind)
  fields["turnIndex"] = Json::number(turn_index.to_double())
  fields["timestamp"] = Json::number(@sys.now().to_double())
  Json::object(fields)
}

///|
/// 收掉可选的远程会话（`defer` 的助手 —— defer 不吃 match 语句）。
fn close_remote(remote : @rtools.RemoteTools?) -> Unit {
  match remote {
    Some(session) => session.close()
    None => ()
  }
}

///|
/// `host:port` →（host, port）。按**最后一个** `:` 拆 —— 端口一定在末尾；
/// v1 不特判裸 IPv6 字面量（写主机名或 `127.0.0.1`）。
fn parse_remote_address(address : String) -> Result[(String, Int), String] {
  let cut = match address.rev_find(":") {
    Some(cut) => cut
    None => return Err("地址要写成 host:port：" + address)
  }
  if cut == 0 || cut == address.length() - 1 {
    return Err("地址要写成 host:port：" + address)
  }
  let host = address[:cut].to_owned()
  let port_text = address[cut + 1:].to_owned()
  let parsed = @json.parse(port_text) catch { _ => Json::null() }
  let value = match parsed {
    Number(n, ..) => n
    _ => return Err("端口不是数字：" + port_text)
  }
  let port = value.to_int()
  if port <= 0 || port > 65535 {
    return Err("端口超出范围：" + port_text)
  }
  Ok((host, port))
}

///|
/// 逗号分隔的清单（CLI 的 `--tools` / `--exclude-tools`）。
fn split_tool_list(text : String) -> Array[String] {
  let out : Array[String] = []
  for item in text.split(",") {
    let name = item.trim().to_owned()
    if !name.is_empty() {
      out.push(name)
    }
  }
  out
}

///|
/// 本次会话开哪些工具：
///
/// 1. `--tools` 给了就**替换**（与 pi 的 `-t` 一致）；否则从
///    `settings.json` 的 `defaultTools` 解析（不配就是平台默认：Windows
///    bash + powershell，其它平台 bash）；
/// 2. `--no-tools` 再清空（内置工具全关）；
/// 3. `--exclude-tools` 最后剔除（与 pi 的 `-xt` 一致）。
async fn selected_tools(config : @provider.PiConfig, args : CliArgs) -> Array[String] {
  let is_windows = @tools.is_windows_env(@env.get_env_vars())
  let base = match args.tools {
    Some(list) => split_tool_list(list)
    None => {
      // pi 老用户的 settings.json 常带着 read/write/edit/bash：非暴露面的名字
      // 会被 resolve_tool_selection 忽略，这里大声说一句，免得「工具怎么变少了」。
      match config.default_tools {
        Some(entries) => {
          let ignored : Array[String] = []
          for entry in entries {
            let name = if entry.has_prefix("+") || entry.has_prefix("-") {
              entry[1:].to_owned()
            } else {
              entry
            }
            if !@tools.exposed_tool_names.contains(name) && !ignored.contains(name) {
              ignored.push(name)
            }
          }
          if !ignored.is_empty() {
            eprintln(
              "[tools] settings.json defaultTools 里的 " +
              ignored.join(", ") +
              " 不是 pi-moon 暴露的工具，已忽略；平台默认 = " +
              (if is_windows { "bash,powershell" } else { "bash" }),
            )
          }
        }
        None => ()
      }
      @tools.resolve_tool_selection(config.default_tools, is_windows)
    }
  }
  let base = if args.no_tools { [] } else { base }
  match args.exclude_tools {
    Some(list) => @tools.exclude_tools(base, split_tool_list(list))
    None => base
  }
}

///|
/// 从配置解析结果造初始状态 —— 与 pi 同源的那几个字段（provider / model /
/// thinking / context window）在这里落进 state，之后 `/model` 之类的入口才能
/// 通过 action 改它们。
fn initial_state(
  resolved : @provider.ResolvedProvider,
  idle_timeout_ms : Int32,
  system_prompt : String,
  tool_names : Array[String],
  session_id : String,
  session_path : String,
) -> @state.AgentState {
  let cwd = match @env.current_dir() {
    Some(cwd) => cwd
    None => "."
  }
  @state.create_initial_state({
    system_prompt,
    provider_name: resolved.provider_name,
    model_id: resolved.model.id,
    thinking_level: resolved.thinking_level,
    tool_names,
    max_turns: None,
    max_llm_attempts: 2,
    llm_timeout_ms: idle_timeout_ms.to_int64(),
    session_id,
    cwd,
    session_path,
    trace: None,
  })
}

///|
/// 配置解析结果 → `ModelSpec`（`ModelInit` / `SessionRestored` 共用一个形状）。
fn resolved_model_spec(
  resolved : @provider.ResolvedProvider,
) -> @action.ModelSpec {
  {
    provider: resolved.provider_name,
    model_id: resolved.model.id,
    thinking_level: resolved.thinking_level,
    reasoning: resolved.model.reasoning,
    capabilities: {
      mid_convo_system_messages: false,
      mid_convo_tool_additions: false,
      developer_role: resolved.model.compat.supports_developer_role,
    },
    context_window: resolved.model.context_window,
  }
}

///|
/// provider 的钩子组。Web 模式不写 stdout（流式增量走 SSE，agent.observe 发的
/// action），should_abort 读传入的中断标志：headless 传恒假的 Ref；Web 模式
/// 每个条目传自己的 abort（/api/abort 定向置真，observer 在新回合开工时复位）。
fn provider_hooks(
  abort : @ref.Ref[Bool],
  web_mode : Bool,
  show_thinking : Bool,
  show_tool_progress : Bool,
  unattended~ : () -> Bool = fn() { false },
) -> @provider.ProviderHooks {
  {
    on_content: async fn(text) {
      if !web_mode {
        @sys.write_out(text) catch {
          _ => ()
        }
      }
    },
    on_thinking: async fn(text) {
      if !web_mode && show_thinking {
        @sys.write_err(text) catch {
          _ => ()
        }
      }
    },
    on_tool_progress: async fn(tool_name, blocks) {
      if !web_mode && show_tool_progress {
        let text = @message.contents_text(blocks)
        let line = match text.rev_find("\n") {
          Some(index) => text[index + 1:].to_owned()
          None => text
        }
        let (line, _) = @tools.truncate_line(line, max_chars=100)
        @sys.write_err("\r\u{001b}[2K[" + tool_name + "] " + line) catch {
          _ => ()
        }
      }
    },
    should_abort: fn() {
      abort.val
    },
    unattended,
    on_tick: async fn(_dispatch) { () },
  }
}

///|
async fn seed(
  agent : @runtime.Agent,
  system_prompt : String,
  tools : Array[@action.PromptToolDefinition],
  model : @action.ModelSpec,
) -> Unit {
  agent.send(@action.PromptInit({ system_prompt, tools, }))
  agent.send(@action.ModelInit(model))
}

///|
/// 会话目录：与 pi 的配置目录放在一起（`<agent dir>/sessions`）。
fn session_directory(config : @provider.PiConfig) -> String {
  config.agent_dir + "/sessions"
}

///|
/// 本次用哪份会话（sessions 目录下的唯一事实来源文件）：
///
/// - `--no-session` → None（不读不写）
/// - `--session <路径或id>` → 恢复（路径直接用；id 先在 cwd 目录扫，再扫其它目录）
/// - `--continue` → cwd 目录里最新的那份；没有则新建
/// - 其余 → 新建（`<ISO 时间戳>_<id>.jsonl`，sessions/ 下唯一一份）
async fn resolve_session_paths(
  config : @provider.PiConfig,
  args : CliArgs,
  cwd : String,
) -> @session.SessionPaths? {
  if args.no_session {
    return None
  }
  match args.session {
    Some(target) => {
      // 先当路径：给的是文件路径就直接用（老习惯不变）。
      if (@sys.exists(target) catch { _ => false }) {
        let id = @session.session_id_from_path(target)
        return Some({ file: target, id, })
      }
      // 再当 id：找不到给明确错误（pi 同样拒绝静默换会话）。
      Some(@session.resolve_session_paths(config.agent_dir, cwd, target))
    }
    None =>
      if args.continue_session {
        // cwd 目录里最新的；没有就新建。
        let directory = session_directory(config) +
          "/" +
          @session.encode_cwd(cwd)
        match @session.latest_session(directory) {
          Some(path) => {
            let id = @session.session_id_from_path(path)
            Some({ file: path, id, })
          }
          None => Some(@session.new_session_paths(config.agent_dir, cwd, @sys.now()))
        }
      } else {
        Some(@session.new_session_paths(config.agent_dir, cwd, @sys.now()))
      }
  }
}

///|
/// 把当前 state 里还没落盘的部分追加进会话文件，并把 `SessionPersisted` 送回环。
///
/// 写失败只报一次到 stderr：游标保留在旧 writer 里，下一次 turn 再重试，
/// 不让磁盘问题打断对话。
async fn persist(
  writer : @session.SessionWriter?,
  agent : @runtime.Agent,
) -> @session.SessionWriter? {
  match writer {
    None => None
    Some(writer) => {
      let (next, cursor) = writer.flush(agent.state) catch {
        err => {
          eprintln("[session] " + err.to_string())
          return Some(writer)
        }
      }
      agent.send(@action.SessionPersisted(cursor)) catch {
        _ => ()
      }
      Some(next)
    }
  }
}

///|
async fn eprintln(text : String) -> Unit {
  @sys.write_err(text + "\n") catch {
    _ => ()
  }
}

///|
/// tokens 段：`N in (+R cache)(+C cache写) / M out`；`with_reasoning` 时末尾
/// 追加 `（思考 K）`（仅 reasoning > 0 时出现）。各段只在对应分量非零时出现。
fn format_tokens(
  usage : @message.Usage,
  with_reasoning~ : Bool,
) -> String {
  let mut text = usage.input_tokens.to_string() + " in"
  if usage.cache_read_tokens > 0 {
    text = text + " (+" + usage.cache_read_tokens.to_string() + " cache)"
  }
  if usage.cache_creation_tokens > 0 {
    text = text + " (+" + usage.cache_creation_tokens.to_string() + " cache写)"
  }
  text = text + " / " + usage.output_tokens.to_string() + " out"
  if with_reasoning && usage.reasoning_tokens > 0 {
    text = text + "（思考 " + usage.reasoning_tokens.to_string() + "）"
  }
  text
}

///|
/// 末行报告（纯函数，wbtest 钉格式）：
/// 行 1 = 会话累计（前缀与修前逐字节一致；无缓存无恢复时整行与旧格式相同）；
/// 行 2 = 本次（会话 − 基线）与末步。
fn format_report(
  state : @state.AgentState,
  baseline : @message.Usage,
) -> String {
  let prefix = "[" +
    state.model.provider +
    "/" +
    state.model.model_id +
    "] " +
    (match state.stop_cause {
      Some(cause) => @common.stop_cause_text(cause)
      None => "-"
    }) +
    "  步=" +
    @trace.trace_stats(state.trace).steps.to_string()
  let total = state.session_usage
  // 零调用（模型一次都没答、也没有恢复历史）：沿用旧口径只打 tokens: -。
  if total.is_zero() && state.usage is None {
    return prefix + "  tokens: -"
  }
  let mut out = prefix + "  tokens: " + format_tokens(total, with_reasoning=false)
  // 浮点尾数（0.0022682999999999996）只在展示时四舍五入到 1e-7。
  if total.cost_total > 0.0 {
    out = out +
      "  cost: " +
      ((total.cost_total * 10000000.0).round() / 10000000.0).to_string()
  }
  let run = @message.sub_usage(total, baseline)
  out +
  "\n  本次 " +
  format_tokens(run, with_reasoning=true) +
  " · 末步 " +
  (match state.usage {
    Some(last) => format_tokens(last, with_reasoning=false)
    None => "-"
  })
}

///|
async fn print_report(
  agent : @runtime.Agent,
  usage_baseline : @message.Usage,
  show_trace : Bool,
) -> Unit {
  let state = agent.state
  if show_trace {
    eprintln(@trace.render_tree(state.trace, max_width=0))
  }
  eprintln(format_report(state, usage_baseline))
}

///|
/// 发起压缩前的快照。
///
/// 只靠 `compaction_epoch` 不够：没什么可压时 epoch 不会变，但那次压缩
/// **真的完成了**（而且会把 `last_compaction` 换成 0 条）。
struct CompactSnapshot {
  epoch : Int32
  record : @state.CompactionRecord?
  error_node : String?
}

///|
fn compact_snapshot(state : @state.AgentState) -> CompactSnapshot {
  {
    epoch: state.compaction_epoch,
    record: state.last_compaction,
    error_node: state.error_node_id,
  }
}

///|
/// 自动压缩：一个回合彻底停下来之后判一次。
///
/// 为什么可以放在这里而不是做成订阅器：`agent.send()` 在**环完全停下来**时
/// 才返回（队列空 + effect 队列空），那一刻正是唯一安全的压缩时机 —— 压缩要
/// 整份换掉 messages，而 LLM 还在流 / 工具还在跑时换，那条流回来就找不到
/// 自己的 toolCallId 了。
///
/// `enabled` 关掉的只是**自动**压缩：手动 `/compact` 照旧能用。
async fn maybe_auto_compact(agent : @runtime.Agent, enabled : Bool) -> Unit {
  if !enabled {
    return
  }
  let state = agent.state
  if state.phase != @common.Idle || state.compacting {
    return
  }
  let decision = @loop.decide_compaction(state, false)
  if !decision.should {
    return
  }
  let reason = match decision.reason {
    Some(reason) => reason
    None => return
  }
  let before = compact_snapshot(state)
  agent.send(@action.CompactRequest(reason)) catch {
    err => {
      eprintln("[compact] " + err.to_string())
      return
    }
  }
  report_compaction(agent, before)
}

///|
/// 压完（或压失败）之后的一句话。
///
/// `before` 是发起压缩那一刻的快照：epoch 变大了说明真的换过历史；
/// `last_compaction` 变了说明压了一次「0 条」（没什么可压）；两者都没变、
/// 但 error 节点换了，才是失败。三种都要说 —— 静默是这里最坏的行为
/// （用户以为压了，实际历史一个字没动）。
async fn report_compaction(
  agent : @runtime.Agent,
  before : CompactSnapshot,
) -> Unit {
  let state = agent.state
  if state.compaction_epoch > before.epoch {
    match state.last_compaction {
      Some(record) =>
        eprintln(
          "[compact] " +
          record.reason.text() +
          "：" +
          record.summarized_count.to_string() +
          " 条 → " +
          record.kept_count.to_string() +
          " 条（压缩前约 " +
          record.tokens_before.to_string() +
          " tokens）",
        )
      None => ()
    }
  } else if state.last_compaction != before.record {
    eprintln("[compact] 没什么可压的")
  } else if state.error_node_id != before.error_node &&
    state.stop_cause == Some(@common.CauseCompactError) {
    eprintln("[compact] 失败：" + state.error.unwrap_or("未知错误"))
  } else {
    eprintln("[compact] 没什么可压的")
  }
}

///|
/// 字典序比较。这个工具链里的 `String::compare` 不对称
/// （`"tdd".compare("recap")` 是 -1，反倒是 1），排序不能用；
/// 按 code unit 逐位比，横幅里的名单都是普通标识符，够用。
fn text_less(a : String, b : String) -> Bool {
  let la = a.length()
  let lb = b.length()
  let shared = if la < lb { la } else { lb }
  for index in 0..<shared {
    let ca = a[index]
    let cb = b[index]
    if ca != cb {
      return ca < cb
    }
  }
  la < lb
}

///|
/// 用 `text_less` 的稳定排序（见上，`sort_by` + `compare` 不可信）。
fn sort_text(items : Array[String]) -> Array[String] {
  let out = items.copy()
  let n = out.length()
  for i in 0..<n {
    for j in 0..<(n - 1 - i) {
      if text_less(out[j + 1], out[j]) {
        let t = out[j]
        out[j] = out[j + 1]
        out[j + 1] = t
      }
    }
  }
  out
}

///|
/// 启动横幅（pi 的启动画面同形）：进了 prompt 的上下文文件、技能名单、
/// prompt 模板命令、扩展清单，段间空行。横幅画在对话页顶部随对话滚走 ——
/// 技能与命令名要反复对照打，但不能永远占着首屏，这是两个要求的交集。
fn build_banner(
  cwd : String,
  context_files : Array[@context.ContextFile],
  skills : Array[@context.Skill],
  prompts : Array[@context.PromptTemplate],
  extension_labels : Array[String],
  diagnostics : Array[String],
  system_prompt : String,
  remote_banner~ : String?,
) -> Array[String] {
  let home = match @env.get_env_vars().get("USERPROFILE") {
    Some(home) => home
    None => @env.get_env_vars().get("HOME").unwrap_or("")
  }
  let blocks : Array[String] = []
  // 恢复的会话 prompt 是旧的那份：报「进了 prompt 的文件」不能拿现在磁盘上
  // 的清单冒充 —— 模型这轮实际收到的是 system_prompt 里写着的那些。
  // 简化口径：新旧 prompt 都来自同一次装载（新会话或同一次启动），照实报；
  // 只有能从 prompt 文本里认出来时才报，认不出（旧会话的老格式）就报当前的。
  let in_prompt : Array[@context.ContextFile] = []
  for file in context_files {
    if system_prompt.contains("path=\"" + file.path + "\"") {
      in_prompt.push(file)
    }
  }
  let shown_files = if in_prompt.is_empty() &&
    system_prompt.contains("<project_context>") {
    context_files
  } else {
    in_prompt
  }
  if !shown_files.is_empty() {
    let labels : Array[String] = []
    for file in shown_files {
      labels.push(@context.context_display_path(file.path, cwd, home))
    }
    blocks.push("[Context] " + labels.join(", "))
    blocks.push("")
  }
  // 技能照 pi 列**全名册**（含 `disable-model-invocation` 的）——「装了什么」
  // 就报什么；进没进 prompt 是另一回事（prompt 清单本来就不含带那个开关的，
  // 见 render_skills_prompt）。不按 system prompt 反查过滤，也不做标注：
  // 恢复旧会话时横幅报当前装载名册，与 pi 同口径。
  let names : Array[String] = []
  for skill in skills {
    names.push(skill.name)
  }
  if !names.is_empty() {
    blocks.push("[Skills] " + sort_text(names).join(", "))
    blocks.push("")
  }
  if !prompts.is_empty() {
    let commands : Array[String] = []
    for template in prompts {
      commands.push("/" + template.name)
    }
    blocks.push("[Prompts] " + sort_text(commands).join(", "))
    blocks.push("")
  }
  if !extension_labels.is_empty() {
    blocks.push("[Extensions] " + extension_labels.join(", "))
  }
  // 远程模式：来源地址 + 当次生效的远程工具清单（与 PromptInit 同源的那份）。
  match remote_banner {
    Some(text) => {
      if !blocks.is_empty() {
        blocks.push("")
      }
      blocks.push("[Remote tools] " + text)
    }
    None => ()
  }
  if !diagnostics.is_empty() {
    if !blocks.is_empty() {
      blocks.push("")
    }
    blocks.push("[Skill conflicts] " + diagnostics.join("; "))
  }
  blocks
}

///|
async fn run(args : CliArgs) -> Unit {
  let config = @provider.load_pi_config(agent_dir?=args.agent_dir)
  for diagnostic in config.diagnostics {
    eprintln("[config] " + diagnostic)
  }
  // 自身可执行路径注入进程环境：bash/powershell 子进程会继承，
  // 模型靠 $PI_MOON_BIN 调 session get / session patch（二进制不一定在 PATH 上）。
  // 按 PATH 裸名字启动时也注入（解析成绝对路径），否则 prompt 里的
  // `"$PI_MOON_BIN" session get` 直接 command not found（R4 m-2）。
  let self_path = @sys.self_exe_path_resolved()
  if !self_path.is_empty() {
    @env.set_env_var("PI_MOON_BIN", self_path)
  }
  if args.list_models {
    println(config.describe_models())
    return
  }
  let resolved = config.resolve(
    provider?=args.provider,
    model?=args.model,
    api_key?=args.api_key,
    thinking?=args.thinking,
  ) catch {
    err => {
      runtime_failure(err.to_string())
      return
    }
  }
  let options : @provider.ChatOptions = {
    api_key: args.api_key,
    thinking_level: args.thinking,
    temperature: args.temperature,
    max_tokens: args.max_tokens,
    idle_timeout_ms: args.idle_timeout_ms,
    max_call_time_ms: args.max_call_time_ms,
  }
  let cwd = match @env.current_dir() {
    Some(cwd) => cwd
    None => "."
  }
  // 包（settings.json 的 `packages`）：只消费已安装的包。一次解析，三处消费
  // （技能 / prompt 模板 / 扩展）。诊断单独一路，坏包不挡启动。
  let (installed, package_diagnostics) = @packages.resolve(config.agent_dir)
  for diagnostic in package_diagnostics {
    eprintln("[packages] " + diagnostic)
  }
  let package_skill_dirs : Array[String] = []
  let package_prompt_dirs : Array[String] = []
  let package_extensions : Array[@ext.PackageExtension] = []
  for pkg in installed {
    for rel in pkg.skills {
      package_skill_dirs.push(pkg.dir + "/" + rel)
    }
    for rel in pkg.prompts {
      package_prompt_dirs.push(pkg.dir + "/" + rel)
    }
    for rel in pkg.extensions {
      package_extensions.push({ package: pkg.name, dir: pkg.dir, entry: rel })
    }
  }
  // 扩展：默认不装载 —— 不发现、不起宿主、不写缓存（进程与资源零开销）。
  // --ext all 全量；--ext a,b 只装名单里的。名单对不上就报错列出可用项；
  // 这一步校验在任何宿主起来之前完成（见 core/ext 的 prepare_at_startup）。
  // 装载这一下同时也是起常驻宿主，所以仍放在会话 / prompt 之前。
  let ext_startup = @ext.prepare_at_startup(
    cwd,
    config.agent_dir,
    select=args.ext,
    packages=package_extensions,
  )
  for diagnostic in ext_startup.diagnostics {
    eprintln("[ext] " + diagnostic)
  }
  if !ext_startup.unmatched.is_empty() {
    runtime_failure(
      "[ext] 没有这些扩展：" +
      ext_startup.unmatched.join(", ") +
      "；可用：" +
      (if ext_startup.discovered.is_empty() {
        "（无；扩展放在 <agent dir>/extensions、<cwd>/.pi/extensions 或 settings.json 的 packages 里）"
      } else {
        ext_startup.discovered.join(", ") + "（或 --ext all）"
      }),
    )
    return
  }
  if !ext_startup.names.is_empty() {
    eprintln("[ext] 已装载：" + ext_startup.names.join(", "))
  }
  // 运行期名册：`call` 工具、`emit` 事件都走它。空 = 没有能跑的扩展。
  let ext_runtime = ext_startup.runtime
  // 退出前把宿主收掉（关 stdin，宿主自己退）：这段要盖住所有 return、
  // 包括后面那些 `runtime_failure` 的早退。
  defer ext_runtime.close()
  let ext_tools : Array[@action.PromptToolDefinition] = []
  // 已装载的扩展工具默认进声明（与 pi 一致：扩展自己把工具挂上去）；
  // `--no-tools` 与 `--exclude-tools` 对它们同样生效 —— 「关工具」不该只关
  // 一半。扩展本身默认不装载，见 `--ext`。
  if !args.no_tools {
    let excluded = match args.exclude_tools {
      Some(list) => split_tool_list(list)
      None => []
    }
    for definition in ext_startup.tool_definitions {
      if !excluded.contains(definition.name) {
        ext_tools.push({
          name: definition.name,
          description: definition.description,
          parameters: definition.parameters,
        })
      }
    }
  }
  // 新会话的「默认装载」：当前配置 + 当前工具选择 + 上下文文件 + 技能。
  // 恢复会话时这三份只在 fallback 里用 —— prompt 是装载时定下的，原样回来。
  let fallback_tool_names = selected_tools(config, args)
  let context_files = @context.load_context_files(cwd, config.agent_dir)
  let env = @env.get_env_vars()
  let home = match env.get("USERPROFILE") {
    Some(home) => home
    None => env.get("HOME").unwrap_or("")
  }
  // 内置 session 技能首启物化（<agent dir>/skills/session/SKILL.md，已存在
  // 则不碰）：prompt 里只留一行指引，全文走普通技能装载。写在技能装载前，
  // 这样首次启动的清单里就有它。写失败只记诊断，与技能装载同一口径。
  let builtin_skill_diagnostics : Array[String] = []
  @context.ensure_builtin_skills(config.agent_dir, builtin_skill_diagnostics)
  for diagnostic in builtin_skill_diagnostics {
    eprintln("[skills] " + diagnostic)
  }
  let skill_registry = @context.load_skill_registry(
    cwd,
    config.agent_dir,
    home_dir=home,
    extra_paths=args.skill_paths,
    package_dirs=package_skill_dirs,
  )
  for diagnostic in skill_registry.diagnostics {
    eprintln("[skills] " + diagnostic)
  }
  // prompt 模板（pi 的 /命令）：只进横幅与补全，展开在输入侧。
  let prompt_templates = @context.load_prompt_templates(
    cwd,
    config.agent_dir,
    package_dirs=package_prompt_dirs,
  )
  for diagnostic in prompt_templates.1 {
    eprintln("[prompts] " + diagnostic)
  }
  // 会话文件：存在就恢复，不存在就新建。（远程握手要带 session id，
  // 所以这段提到 prompt 组装之前。）
  let paths = resolve_session_paths(config, args, cwd)
  let session_id = match paths {
    Some(paths) => paths.id
    None => "s-" + @sys.now().to_string()
  }
  // 远程工具（RemoteReActAgent）：`--remote-tools <host:port>`（或等价环境
  // 变量 PI_MOON_REMOTE_TOOLS）把内置工具交给远程宿主执行。启动连不上就
  // 明确失败 —— 模型声明与真实可执行的必须一致，不静默退回本地工具。
  let remote_address = match args.remote_tools {
    Some(address) => Some(address)
    None =>
      match env.get("PI_MOON_REMOTE_TOOLS") {
        Some(text) if !text.is_empty() => Some(text)
        _ => None
      }
  }
  let remote : @rtools.RemoteTools? = match remote_address {
    None => None
    Some(address) => {
      let endpoint = match parse_remote_address(address) {
        Ok(endpoint) => endpoint
        Err(error) => {
          runtime_failure("[rtools] " + error)
          return
        }
      }
      let session = @rtools.RemoteTools::connect(
        endpoint.0,
        endpoint.1,
        {
          session_id,
          provider: resolved.provider_name,
          model: resolved.model.id,
        },
      ) catch {
        error => {
          runtime_failure("[rtools] " + error.to_string())
          return
        }
      }
      let names : Array[String] = []
      for definition in session.definitions {
        names.push(definition.name)
      }
      eprintln(
        "[rtools] 已连接 " +
        session.address +
        "（工具：" +
        (if names.is_empty() { "无" } else { names.join(", ") }) +
        "）",
      )
      Some(session)
    }
  }
  // 退出前把远程会话收掉：与扩展宿主的 defer 同一盖法。
  defer close_remote(remote)
  // `/tools` 换集与启动选择共用的声明源：选择规则、差额记账（tools.changed）
  // 与启用检查全部复用现有机制，唯一的变化是查哪张表 —— 本地内置注册表 /
  // 远程宿主注册表。
  let tool_lookup : (Array[String]) -> Array[@action.PromptToolDefinition] =
    match remote {
      Some(session) => fn(names) { session.definitions_for(names) }
      None =>
        fn(names) {
          @tools.definitions_for(
            names,
            shell_default_timeout_seconds=config.shell.default_timeout_seconds,
          )
        }
    }
  // 新会话的声明清单：选择规则（`-t` 替换 / settings.defaultTools 的 +/- /
  // `--no-tools` / `--exclude-tools`）两种模式共用同一份（`selected_tools`，
  // 即上面的 `fallback_tool_names`），只换**声明来源**（见 `tool_lookup`；
  // 查表口径与本地逐条一致，见 `RemoteTools::definitions_for`）。
  let base_definitions : Array[@action.PromptToolDefinition] = tool_lookup(
    fallback_tool_names,
  )
  // 远程工具没有本地 snippet（prompt_snippet 描述的是本地执行细节）：名字与
  // 描述照扩展工具的口径进 system prompt。注意 `with_ext_tools` 是**原地**
  // 追加 —— 这里必须给副本，否则 ext_tools 会被推进声明清单两次。
  let remote_extra : Array[@action.PromptToolDefinition] = match remote {
    Some(_) => {
      let copy : Array[@action.PromptToolDefinition] = []
      for definition in base_definitions {
        copy.push(definition)
      }
      copy
    }
    None => []
  }
  let prompt_tool_names = match remote {
    Some(_) => []
    None => fallback_tool_names
  }
  let fallback_prompt : @action.PromptInitData = {
    system_prompt: build_system_prompt(
      cwd,
      prompt_tool_names,
      with_ext_tools(remote_extra, ext_tools),
      context_files,
      skill_registry.skills,
    ),
    tools: with_ext_tools(base_definitions, ext_tools),
  }
  let fallback_model = resolved_model_spec(resolved)
  let loaded = match paths {
    Some(paths) =>
      // 集成说明：旧接口的 trace_path 参数随独立轨迹层级消失 —— 会话文件
      // 本身就是原 trace JSONL，load_session 一把装回消息与轨迹。
      @session.load_session(paths.file, session_id) catch {        err => {
          eprintln("[session] " + err.to_string())
          None
        }
      }
    None => None
  }
  let prompt_data = match loaded {
    Some(loaded) =>
      match loaded.prompt {
        Some(prompt) => prompt
        None => fallback_prompt
      }
    None => fallback_prompt
  }
  let current_tools = match loaded {
    Some(loaded) =>
      match loaded.tools {
        Some(tools) => tools
        None => prompt_data.tools
      }
    None => prompt_data.tools
  }
  // 恢复的会话可能带着上次装载的扩展工具声明；本次没有能跑它们的宿主时，
  // 这些名字没有任何执行位置会认领（路由链：扩展 → 远程 → 本地，本地只认
  // 内置）。声明与可执行必须一致 —— 与 --remote-tools 连不上就退出是同一
  // 条原则。从本次声明里去掉并说一声；会话文件不动。
  let (current_tools, missing_ext) = drop_unexecutable(current_tools, ext_runtime, remote)
  if !missing_ext.is_empty() {
    eprintln(
      "[ext] 会话里声明的扩展工具本次没有宿主，已不再声明：" +
      missing_ext.join(", ") +
      "（需要它们就用 --ext all 或名单启动）",
    )
  }
  let model_spec = match loaded {
    Some(loaded) =>
      match loaded.model {
        Some(model) => model
        None => fallback_model
      }
    None => fallback_model
  }
  let active_tool_names : Array[String] = []
  for tool in current_tools {
    active_tool_names.push(tool.name)
  }
  // `[Remote tools]` 横幅段：地址 + **当前声明**里归远程注册表的那部分 ——
  // 恢复的会话以恢复的声明为准，不是启动选择（新会话两者相同）。
  let remote_banner : String? = match remote {
    Some(session) => {
      let names : Array[String] = []
      for tool in current_tools {
        if session.owns(tool.name) {
          names.push(tool.name)
        }
      }
      Some(
        session.address +
        " · " +
        (if names.is_empty() { "无" } else { names.join(", ") }),
      )
    }
    None => None
  }
  // Web 模式（交互）的中断标志：headless 钩子用（恒假；/api/abort 的定向中断
  // 走各条目自己的标志，见 provider_hooks / 工厂）。headless（-p / 管道）下
  // 终端中断就是杀进程，不需要软中断。headless 是纯自主执行（没人看会话），
  // unattended 恒真 —— 每个请求尾部都带自主收尾 note；Web 模式的这组钩子只
  // 是占位（真正的条目钩子经工厂另造）。
  let web_abort : @ref.Ref[Bool] = @ref.Ref(false)
  let web_mode = args.interactive
  let hooks = provider_hooks(
    web_abort,
    web_mode,
    args.show_thinking,
    args.show_tool_progress,
    unattended=fn() { true },
  )
  // 恢复装载段（两模式共用）：headless 直接 send；Web 模式经工厂装进各条目。
  let restore_data : @action.SessionRestoredData? = match loaded {
    Some(loaded) =>
      Some({
        prompt: prompt_data,
        tools: current_tools,
        model: model_spec,
        messages: loaded.messages,
        trace: loaded.trace,
        persisted_seq: loaded.persisted_seq,
        usage: loaded.usage,
      })
    None => None
  }
  // Web 模式的宿主调用串行锁：扩展 / 远程宿主的行协议一次只有一条在途
  // （core/rpc/rpc.mbt 硬约束：读到的响应 id 对不上就丢掉继续等），多 Agent
  // 并发调同一宿主会互相吃掉响应而永久挂起 —— 全部调用与 emit 过同一把锁。
  let host_lock : @async.Mutex = @async.Mutex::Mutex()
  // 扩展注册的工具接进同一条工具 effect：名字归扩展就交给宿主跑，归远程
  // 注册表就交远程宿主跑，其余照旧本地执行（路由链见 `run_tools_with_hooks`）。
  // 两个事件（`tool_execution_start/end`）对所有工具都发，与 pi 同口径 ——
  // 扩展靠它做审计 / 提醒。宿主调用经 web_serial 持 host_lock 串行。
  let external : @provider.ExternalTools? = if ext_runtime.is_empty() {
    None
  } else {
    Some({
      owns: fn(name) { ext_runtime.owns(name) },
      run: async fn(call) {
        web_serial(host_lock, async fn() { ext_runtime.call_tool(call) })
      },
      emit: async fn(event, payload) {
        let parsed = @json.parse(payload) catch { _ => Json::object(Map([])) }
        web_serial(host_lock, async fn() { ext_runtime.emit(event, parsed) })
      },
    })
  }
  let remote_executor : @provider.RemoteExecutor? = match remote {
    Some(session) =>
      Some({
        owns: fn(name) { session.owns(name) },
        run: async fn(call) {
          let outcome = web_serial(host_lock, async fn() { session.call_tool(call) })
          // 故障诊断（含宿主噪音行）进 stderr：会话文件与轨迹记的是结果，
          // 逐行诊断在这里；措辞里已带上宿主最近的噪音（console 之类）。
          if outcome.is_error {
            eprintln(
              "[rtools] " +
              call.name +
              ": " +
              first_line(@message.contents_text(outcome.content)),
            )
          }
          outcome
        },
      })
    None => None
  }
  // 会话写句柄（两模式都要）：恢复的会话游标接在盘上位置，新会话从 0 写起。
  let mut writer : @session.SessionWriter? = match paths {
    Some(paths) =>
      Some(
        match loaded {
          Some(loaded) =>
            @session.SessionWriter::restored(paths.file, loaded)
          None =>
            @session.SessionWriter::new(paths.file, session_id)
        },
      )
    None => None
  }
  // Web 模式（交互 = Web UI）：起本地 HTTP 服务，浏览器就是唯一的界面。
  // 0 号条目与后续条目都经工厂造，保证 hooks / effect 表 / 宿主锁同一套。
  if web_mode {
    let web_factory : WebAgentFactory = {
      create: async fn(session_id, restore, abort, unattended, session_path) -> @runtime.Agent {
        // unattended 读条目自己的 Ref（同 abort 的同源规则）：读者增减时刻由
        // 桥置位，hooks 只在组装请求时问一次。
        let hooks = provider_hooks(abort, true, args.show_thinking, args.show_tool_progress, unattended=fn() { unattended.val })
        let table = match remote_executor {
          Some(runner) =>
            @provider.effect_table_with_hooks(config, options, hooks, external?, remote=runner)
          None => @provider.effect_table_with_hooks(config, options, hooks, external?)
        }
        let agent = @runtime.Agent::new(
          initial_state(
            resolved,
            args.idle_timeout_ms,
            prompt_data.system_prompt,
            active_tool_names,
            session_id,
            session_path,
          ),
          table,
          fn() { @sys.now() },
        )
        // 扩展的事件钩子：`turn_start` / `turn_end` 由环上的 action 流送出去
        // （送达推迟到下一个 effect 边界，见 `@runtime.EventSink`）。
        // emit 走 external 的包装（内部持 host_lock）。
        if !ext_runtime.is_empty() {
          let turns = @ref.Ref(0)
          agent.deliver_actions({
            deliver: async fn(action) {
              match action {
                @action.TurnStart => {
                  turns.val = turns.val + 1
                  (external.unwrap().emit)("turn_start", turn_payload("turn_start", turns.val).stringify())
                }
                @action.TurnEnd =>
                  (external.unwrap().emit)("turn_end", turn_payload("turn_end", turns.val).stringify())
                _ => ()
              }
            },
          })
        }
        // 这个 Agent 还没有驱动任务：send 是安全的（装载跑完就停）。
        // observer 不在这里设 —— 条目的 web_attach_observer 另挂。
        match restore {
          Some(data) => agent.send(@action.SessionRestored(data))
          None => seed(agent, prompt_data.system_prompt, current_tools, model_spec)
        }
        // 压缩参数读 `settings.json` 的 `compaction` 段（与 pi 同一份配置）。
        agent.send(@action.CompactSettingsChanged(config.compaction))
        agent
      },
    }
    // abort / unattended Ref 必须同源：工厂造 agent0 时 hooks 读它们，
    // run_web_server 里 0 号条目的两个字段也是它们 —— /api/abort 对 0 号/被收养
    // 条目才有效，0 号条目的无头 API 请求（有读者在读）不算「没人看」（评审 F1）。
    let abort0 : @ref.Ref[Bool] = @ref.Ref(false)
    let unattended0 : @ref.Ref[Bool] = @ref.Ref(false)
    let agent0 = (web_factory.create)(
      session_id,
      restore_data,
      abort0,
      unattended0,
      match paths {
        Some(paths) => paths.file
        None => ""
      },
    ) catch {
      err => {
        runtime_failure(err.to_string())
        return
      }
    }
    match loaded {
      Some(loaded) =>
        eprintln(
          "[session] 恢复 " +
          paths.unwrap_or({ file: "(内存)", id: session_id, }).file +
          "（" +
          loaded.messages.length().to_string() +
          " 条消息 / " +
          loaded.trace.order.length().to_string() +
          " 个节点）",
        )
      None => ()
    }
    run_web_server(
      agent0,
      config,
      abort0,
      unattended0,
      web_factory,
      writer,
      paths,
      cwd,
      active_tool_names,
      prompt_data.system_prompt,
      skill_registry.skills,
      tool_lookup,
      ext_tools,
    )
    return
  }
  let table = match remote_executor {
    Some(runner) =>
      @provider.effect_table_with_hooks(config, options, hooks, external?, remote=runner)
    None => @provider.effect_table_with_hooks(config, options, hooks, external?)
  }
  let agent = @runtime.Agent::new(
    initial_state(
      resolved,
      args.idle_timeout_ms,
      prompt_data.system_prompt,
      active_tool_names,
      session_id,
      match paths {
        Some(paths) => paths.file
        None => ""
      },
    ),
    table,
    fn() { @sys.now() },
  )
  // 扩展的事件钩子：`turn_start` / `turn_end` 由环上的 action 流送出去
  // （送达推迟到下一个 effect 边界，见 `@runtime.EventSink`）。
  if !ext_runtime.is_empty() {
    let turns = Ref(0)
    agent.deliver_actions({
      deliver: async fn(action) {
        match action {
          @action.TurnStart => {
            turns.val = turns.val + 1
            ext_runtime.emit("turn_start", turn_payload("turn_start", turns.val))
          }
          @action.TurnEnd =>
            ext_runtime.emit("turn_end", turn_payload("turn_end", turns.val))
          _ => ()
        }
      },
    })
  }
  // stdout 只留给模型回答：诊断与工具日志全走 stderr（先收集，跑完再打）。
  let notices : Array[String] = []
  agent.observe(action => {
    match action {
      @action.LlmFailed(data) =>
        notices.push("[llm failed: " + data.kind.name() + "] " + data.error)
      @action.ToolStart(call) => notices.push("[tool] " + call.name)
      _ => ()
    }
  })
  // 恢复或装载（writer 已在上面建好）。restore_data 是两模式共用的那份。
  match loaded {
    Some(loaded) => {
      agent.send(
        @action.SessionRestored(restore_data.unwrap()),
      ) catch {
        err => {
          runtime_failure(err.to_string())
          return
        }
      }
      eprintln(
        "[session] 恢复 " +
        paths.unwrap_or({ file: "(内存)", id: session_id, }).file +
        "（" +
        loaded.messages.length().to_string() +
        " 条消息 / " +
        loaded.trace.order.length().to_string() +
        " 个节点）",
      )
    }
    None => {
      seed(agent, prompt_data.system_prompt, current_tools, model_spec) catch {
        err => {
          runtime_failure(err.to_string())
          return
        }
      }
      writer = persist(writer, agent)
    }
  }
  // 压缩参数读 `settings.json` 的 `compaction` 段（与 pi 同一份配置）。
  agent.send(@action.CompactSettingsChanged(config.compaction)) catch {
    err => {
      runtime_failure(err.to_string())
      return
    }
  }
  if !web_mode {
    eprintln(
      "[" +
      agent.state.provider_name +
      "/" +
      agent.state.model_id +
      " (thinking=" +
      agent.state.thinking_level +
      ")]  tools=" +
      (if active_tool_names.is_empty() {
        "(none)"
      } else {
        active_tool_names.join(",")
      }) +
      "  session=" +
      (match paths {
        Some(paths) => paths.id
        None => "(不落盘)"
      }) +
      "  按 Ctrl-C 中断（流式输出在 stdout，诊断在 stderr）",
    )
  }
  // 「本次」的基线：恢复块之后、第一句话之前对会话累计快照（Agent::send
  // 跑到环静止，await 返回时 session_usage 已是恢复值；无恢复时为 0）。
  let usage_baseline = agent.state.session_usage
  // headless 继续：一次性 prompt / 管道输入（Web 模式已在上面 return）。
  // 一次性 prompt：`-p` 给了就跑；没给且不是交互模式则把 stdin 整段当 prompt。
  let one_shot : String? = match args.prompt {
    Some(prompt) => Some(prompt.trim(chars=" \t\r\n").to_owned())
    None =>
      if args.interactive {
        None
      } else {
        let text = @sys.read_stdin_all() catch { _ => "" }
        Some(text.trim(chars=" \t\r\n").to_owned())
      }
  }
  match one_shot {
    Some(text) =>
      if text.is_empty() {
        usage_failure("missing value for -p/--prompt (or stdin)")
        return
      } else {
        let text = expand_skill_input(text, skill_registry.skills) catch {
          err => {
            eprintln("[skill] " + err.to_string())
            return
          }
        }
        agent.send(@action.UserMessage({ text, content: [], })) catch {
          err => {
            runtime_failure(err.to_string())
            return
          }
        }
        @sys.write_out("\n") catch {
          _ => ()
        }
        maybe_auto_compact(agent, config.compaction.enabled)
        writer = persist(writer, agent)
      }
    None => ()
  }
  // 工具进度是原地刷新的一行；收尾时擦掉它，别把后面的报告弄脏。
  if args.show_tool_progress {
    @sys.write_err("\r\u{001b}[2K") catch {
      _ => ()
    }
  }
  writer = persist(writer, agent)
  for notice in notices {
    eprintln(notice)
  }
  print_report(agent, usage_baseline, !args.no_trace)
  // 恢复提示：真落过盘、说过话才提。
  match paths {
    Some(paths) =>
      if agent.state.messages.length() > 0 {
        eprintln("To resume this session: pi-moon --session " + paths.id)
      }
    None => ()
  }
  let _ = writer
}

///|

///|
/// 输入里的 `/skill:<name>` 展开成 XML 块（只在开头匹配时才读文件）。
/// Web UI 与 -p 共用。
async fn expand_skill_input(
  text : String,
  skills : Array[@context.Skill],
) -> String {
  if !text.has_prefix("/skill:") {
    return text
  }
  @context.expand_skill_command(text, skills, async fn(path : String) -> String {
    @sys.read_text_lossy(path) catch {
      err => abort("read: " + err.to_string())
    }
  })
}

///|
/// 参数错误：打用法。
async fn usage_failure(error : String) -> Unit {
  eprintln("error: " + error)
  eprintln("")
  eprintln(usage)
  @sys.exit_with(1)
}

///|
/// 运行期错误（配置 / 网络 / 预算）：只打一句，不糊一屏用法。
async fn runtime_failure(error : String) -> Unit {
  eprintln("error: " + error)
  @sys.exit_with(1)
}

// ─── session get / session patch ─────────────────────────────────────────────
//
// 对自身会话的查看与修改。事实来源是 sessions/ 下的会话 JSONL；get 把它回放成
// 带 ref 的 transcript 中间态，patch 以 ref 定位原始记录、追加投影
// （append-only），追加前先做完整性校验，不过就不写。

///|
/// 从 `--session <路径|id>` 解析出事实来源文件。id 走 sessions/ 目录解析。
async fn session_file_of(
  agent_dir : String,
  target : String,
) -> String raise @session.SessionError {
  if (@sys.exists(target) catch { _ => false }) {
    return target
  }
  let cwd = match @env.current_dir() {
    Some(cwd) => cwd
    None => "."
  }
  let paths = @session.resolve_session_paths(agent_dir, cwd, target)
  paths.file
}

///|
/// 子命令公用的选项解析：`--session/-s <路径|id>`（必填），
/// `--agent-dir <dir>`（id 解析用，默认 PI_MOON_AGENT_DIR / PI_CODING_AGENT_DIR 或 ~/.pi-moon/agent）。
/// 可选 flag 用 session_flag_opt；本函数在 flag 缺席时才报错。
async fn session_flag(
  argv : Array[String],
  name : String,
) -> String raise CliError {
  match session_flag_opt(argv, name) {
    Some(value) => value
    None => raise MissingValue(flag=name)
  }
}

///|
/// 可选 flag：给了返回值（内联 `--x=v` 或下一参数），没给返回 None，
/// 给了但缺值报 MissingValue。
async fn session_flag_opt(
  argv : Array[String],
  name : String,
) -> String? raise CliError {
  let mut index = 2
  while index < argv.length() {
    let arg = argv[index]
    let (flag, inline) = match arg.find("=") {
      Some(at) => (arg[:at].to_owned(), Some(arg[at + 1:].to_owned()))
      None => (arg, None)
    }
    if flag == name {
      match inline {
        Some(value) => return Some(value)
        None => {
          if index + 1 >= argv.length() {
            raise MissingValue(flag~)
          }
          return Some(argv[index + 1])
        }
      }
    }
    index = index + 1
  }
  None
}

///|
/// 子命令参数严格化（返回错误文案，None = 通过；由调用方决定怎么报）：
/// argv[2:] 里每个参数必须是已知 flag（`--x value` 或 `--x=value`）。
/// 未知 flag / 重复 flag / 位置参数都拒 —— 静默忽略拼错的 flag
/// （如 --jsonpth）会让过滤悄悄失效，比报错更糟。
fn session_args_check(
  argv : Array[String],
  allowed : Array[String],
) -> String? {
  let mut index = 2
  let seen : Array[String] = []
  while index < argv.length() {
    let arg = argv[index]
    let (flag, inline) = match arg.find("=") {
      Some(at) => (arg[:at].to_owned(), true)
      None => (arg, false)
    }
    if !flag.has_prefix("--") {
      return Some("session 子命令不接受位置参数：" + arg)
    }
    if !allowed.contains(flag) {
      return Some("未知参数 " + flag + "（可用：" + allowed.join(" ") + "）")
    }
    if seen.contains(flag) {
      return Some("参数重复：" + flag)
    }
    seen.push(flag)
    // 裸 flag（无内联值）按 session_flag 的语义吃掉下一个 token 当值 ——
    // 值本身不是位置参数。
    if !inline {
      index = index + 1
    }
    index = index + 1
  }
  None
}

///|
/// get / patch 公用的会话目标解析，覆盖顺序：显式 `--session` >
/// 环境变量 `PI_MOON_SESSION`（非空）> `MissingValue`。env 由调用方注入
/// （`@env.get_env_vars()`），白盒测试不改进程环境就能覆盖三分支。
/// 空串 env 视为未设（`--no-session` 会话不注入该变量；手工 export 空串
/// 也不该被当成路径）。
async fn session_target(
  argv : Array[String],
  env : Map[String, String],
) -> String raise CliError {
  let explicit = session_flag(argv, "--session") catch {
    MissingValue(_) => ""
    err => raise err
  }
  if !explicit.is_empty() {
    return explicit
  }
  match env.get("PI_MOON_SESSION") {
    Some(value) =>
      if !value.is_empty() {
        return value
      }
    None => ()
  }
  raise MissingValue(flag="--session")
}

///|
async fn session_agent_dir(argv : Array[String]) -> String {
  let explicit = session_flag(argv, "--agent-dir") catch { _ => "" }
  if !explicit.is_empty() {
    return explicit
  }
  // 与 resolve_agent_dir 同一覆盖顺序（USERPROFILE 也查，Windows 下不漂移）。
  @provider.resolve_agent_dir(@env.get_env_vars())
}

///|
/// `pi-moon session get --session <file|id> [--jsonpath '<expr>']`
///
/// 把事实来源 JSONL 回放成 transcript（中间态，每条带 ref）打到 stdout。
/// `--jsonpath` 给出时按规划 §3.3/§3.4：表达式的根是整份 transcript
/// （transcript_json 输出的 {session,file,model,entries} 对象），求值
/// 输出**匹配节点**的 JSON 数组（0 个 → []）打到 stdout；查询串不合法
/// 则报错退出（stderr 带位置与原因）。
async fn session_get(argv : Array[String]) -> Unit raise {
  match session_args_check(argv, ["--session", "--agent-dir", "--jsonpath"]) {
    Some(error) => {
      usage_failure(error)
      return
    }
    None => ()
  }
  let target = session_target(argv, @env.get_env_vars()) catch {
    _ => {
      usage_failure("session get 需要 --session <file|id>（或设 PI_MOON_SESSION）")
      return
    }
  }
  let filter : String? = session_flag_opt(argv, "--jsonpath") catch {
    err => raise err
  }
  let path = session_file_of(session_agent_dir(argv), target)
  let file = match @session.read_transcript(path) {
    Some(file) => file
    None => {
      runtime_failure("会话文件不存在或不可读: " + path)
      return
    }
  }
  match filter {
    // 无过滤：逐条 stringify 拼顶层形状（规划 §3.4 原意，golden 锁）。
    None => {
      let lines : Array[String] = []
      for entry in file.entries {
        lines.push(@session.transcript_entry_json(entry).stringify())
      }
      println(@session.transcript_output(file, lines))
    }
    Some(query) =>
      match session_get_filtered(file, query) {
        Ok(values) => println(values.stringify())
        Err(err) =>
          runtime_failure(
            "--jsonpath 表达式非法（位置 " +
            err.at.to_string() +
            "）：" +
            err.message,
          )
      }
  }
}

///|
/// get 的 --jsonpath（规划 §3.3/§3.4）：对 transcript_json(file) 整体
/// 求值，输出匹配节点数组（0 个 → []）；查询串本身不合法返回 Err
/// （JsonPathError.at 是出错处字符下标，stderr 文案要带上）。
fn session_get_filtered(
  file : @session.TranscriptFile,
  query : String,
) -> Result[Json, @session.JsonPathError] {
  match @session.eval_jsonpath(@session.transcript_json(file), query) {
    Ok(values) => Ok(Json::array(values))
    Err(err) => Err(err)
  }
}

///|
/// `pi-moon session patch --session <file|id> --json '<patch>'`
///
/// patch 形状：{"target":{"line":N},"action":"replace|delete|insert_after",
/// "message":{…},"by":"agent","reason":"…"}。字段级：op 带 "path"（JSON
/// Pointer，RFC 6901）打消息内部字段，replace/insert_after 必带 "value"、
/// delete 禁带；落盘动作恒为整条 replace + field:{action,path,value?} 审计。
/// 追加投影前先校验完整性，校验不过文件不动，错误清单打到 stderr、
/// 退出码非零。
async fn session_patch(argv : Array[String]) -> Unit raise {
  match session_args_check(argv, ["--session", "--agent-dir", "--json"]) {
    Some(error) => {
      usage_failure(error)
      return
    }
    None => ()
  }
  let target = session_target(argv, @env.get_env_vars()) catch {
    _ => {
      usage_failure("session patch 需要 --session <file|id>（或设 PI_MOON_SESSION）")
      return
    }
  }
  let patch_text = session_flag(argv, "--json") catch {
    _ => {
      usage_failure("session patch 需要 --json '<patch>'")
      return
    }
  }
  let patch = @json.parse(patch_text) catch {
    _ => {
      runtime_failure("--json 不是合法 JSON")
      return
    }
  }
  let path = session_file_of(session_agent_dir(argv), target)
  let outcome = @session.apply_patch(path, patch)
  // 结果一律往 stdout 打一行 JSON（机器可读，含 written / line / errors）；
  // stderr 另给人话错误与告警。模型在 bash 里只看 stdout，不能让 written
  // 信号只活在库里。
  println(@session.patch_outcome_json(outcome).stringify())
  if outcome.ok {
    return
  }
  for error in outcome.errors {
    eprintln("error: " + error)
  }
  if outcome.written {
    eprintln(
      "warning: 文件已写入但重读校验失败 —— 不要盲目重试，先 session get 看现状",
    )
  }
  @sys.exit_with(1)
}

///|
/// 不依赖方法解析，按变体取文案（suberror 的 `to_string` 在 `Error` 上会被
/// 当成 Debug 打印成限定名）。
fn cli_error_text(err : CliError) -> String {
  match err {
    MissingValue(flag~) => "missing value for " + flag
    UnknownFlag(flag~) => "unknown flag: " + flag
    BadNumber(value~) => "not a number: " + value
    BadExt(value~) => "--ext 的值不对：" + value + "（写 all、none 或逗号分隔的扩展名）"
    BadTimeout(flag~, value~) =>
      flag + " 必须是正数秒（可小数），收到：" + value
  }
}

///|
async fn main {
  let argv = @sys.cli_args()
  // 子命令：`pi-moon session get` / `pi-moon session patch`。
  // 模型在 bash 里靠注入的 $PI_MOON_SESSION 跑这两条，不必显式传。
  if argv.length() >= 2 && argv[0] == "session" {
    match argv[1] {
      "get" => {
        session_get(argv) catch {
          err => runtime_failure(err.to_string())
        }
        return
      }
      "patch" => {
        session_patch(argv) catch {
          err => runtime_failure(err.to_string())
        }
        return
      }
      _ => {
        usage_failure("unknown subcommand: session " + argv[1])
        return
      }
    }
  }
  let args = parse_args(argv) catch {
    err => {
      usage_failure(cli_error_text(err))
      return
    }
  }
  if args.help {
    println(usage)
    return
  }
  run(args) catch {
    err => runtime_failure(err.to_string())
  }
}
