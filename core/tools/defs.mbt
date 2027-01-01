// 内置工具表：名字、描述、参数 schema、启用状态。
//
// 与 pi（`@earendil-works/pi-coding-agent`）同一套拼写，描述与参数 schema 逐字
// 照搬官方工具定义（常量已展开成字面量）。这样模型看到的工具说明、以及网关收
// 到的 schema，与 pi 那边一致。
//
// 两个名单，别混：
// - `builtin_tool_names`：**有内置实现**的名字（8 个，与 pi 的
//   `BUILTIN_TOOL_NAMES` / 远程工具宿主注册表一致；`is_builtin_tool` /
//   `builtin_tool_definition` 查这张表）；
// - `exposed_tool_names`：**暴露给模型**的工具面（只有 shell；默认开关在
//   `pi_default_tool_names` / `windows_default_tool_names`，再由
//   `resolve_tool_selection()` 按 `settings.json` 的 `defaultTools` 改写）。

///|
/// 有内置实现的名字（完整名单，与 pi 的 `BUILTIN_TOOL_NAMES` 和远程工具宿主
/// 注册表同一套：四基本工具 + powershell / grep / find / ls）。
/// `is_builtin_tool` / `builtin_tool_definition` / 远程名单比对查这张表。
pub let builtin_tool_names : Array[String] = [
  "read", "write", "edit", "bash", "powershell", "grep", "find", "ls",
]

///|
/// 暴露给模型的工具面：只有 shell。读文件、改文件、改会话都走 bash（会话
/// 自身的查看 / 修改靠注入的 `PI_MOON_SESSION` 路径 + `pi-moon session get`
/// / `pi-moon session patch` 子命令，见 `core/session/transcript.mbt`）。
/// 执行侧保留其它名字的实现（远程工具注册表可能用到），但模型看不到。
pub let exposed_tool_names : Array[String] = ["bash", "powershell"]

///|
/// 默认开启集合（非 Windows）：只有 bash。`resolve_tool_selection()` 的增删
/// 补丁语义照旧。
pub let pi_default_tool_names : Array[String] = ["bash"]

///|
/// 默认开启集合（Windows）：bash + powershell。很多 Windows 机器没有 bash，
/// 只有 PowerShell；两个 shell 都开，模型按环境挑能跑的。
pub let windows_default_tool_names : Array[String] = ["bash", "powershell"]

///|
/// 与 pi 的 `resolveDefaultTools()` 逐条一致，外加平台默认与暴露面过滤：
///
/// 1. `entries` 为空（或没配）→ 用平台默认（Windows：bash + powershell；
///    其它平台：bash）；
/// 2. 出现**不带前缀**的名字 → 整份替换，但只保留 `exposed_tool_names` 里的
///    成员 —— pi 老用户的 `settings.json` 常写着 `read/write/edit/bash`，
///    不过滤会把 bash-only 工具面静默打回四个工具；过滤后非空才生效，
///    全被滤掉则回平台默认（CLI 侧对被忽略的名字打 stderr 提示）；
/// 3. 只有 `+name` / `-name` → 先取平台默认清单，再按顺序增删（加减的名字
///    同样必须在暴露面内，否则忽略）。
///
/// CLI 的 `-t/--tools` 直接传 `split_tool_list`，不经本函数 —— 显式点名仍是
/// 逃生口。其余未知名字不报错也不剔除（pi 同款行为）。
pub fn resolve_tool_selection(
  entries : Array[String]?,
  is_windows : Bool,
) -> Array[String] {
  let defaults = if is_windows {
    windows_default_tool_names.copy()
  } else {
    pi_default_tool_names.copy()
  }
  let entries = match entries {
    Some(entries) => entries
    None => return defaults
  }
  let plain : Array[String] = []
  for entry in entries {
    if !is_modifier(entry) && exposed_tool_names.contains(entry) && !plain.contains(entry) {
      plain.push(entry)
    }
  }
  // 「有 plain 就替换，没有 plain 才用默认」—— 空数组也走默认那一支。
  let tools = if plain.is_empty() { defaults } else { plain.copy() }
  for entry in entries {
    if !is_modifier(entry) {
      continue
    }
    let name = entry[1:].to_owned()
    // 加减的名字同样必须在暴露面内，否则忽略（+grep 这类在 pi-moon 里没有定义）。
    if !exposed_tool_names.contains(name) {
      continue
    }
    let index = tools.search(name)
    match index {
      Some(index) => if entry.has_prefix("-") { let _ = tools.remove(index) }
      None => if entry.has_prefix("+") && !name.is_empty() { tools.push(name) }
    }
  }
  tools
}

///|
fn is_modifier(entry : String) -> Bool {
  entry.has_prefix("+") || entry.has_prefix("-")
}

///|
/// 从清单里去掉一批名字（CLI 的 `--exclude-tools`；pi 的 `-xt`）。
pub fn exclude_tools(
  names : Array[String],
  excluded : Array[String],
) -> Array[String] {
  let out : Array[String] = []
  for name in names {
    if !excluded.contains(name) {
      out.push(name)
    }
  }
  out
}

///|
/// 这个名字有没有内置实现。
pub fn is_builtin_tool(name : String) -> Bool {
  builtin_tool_names.contains(name)
}

///|
/// shell 工具的默认超时（秒）：单一事实源。settings.json 的
/// `shell.defaultTimeoutSeconds` 缺省 / 非法时回落到这里；schema 文案、
/// 工具描述与 exec 的实际生效值都引用它。`0` 表示显式关闭默认超时。
pub let default_shell_timeout_seconds : Int32 = 300

///|
/// 把名字清单翻成「发给模型的工具定义」。
///
/// 输出按 `builtin_tool_names` 的**声明顺序**排列（与 pi 的 `getTools()` 一致：
/// 它总是遍历 `BUILTIN_TOOL_NAMES` 再按开关过滤，所以声明顺序不随
/// `defaultTools` 的书写顺序变）。未知名字直接跳过。
pub fn definitions_for(
  names : Array[String],
  shell_default_timeout_seconds~ : Int32 = default_shell_timeout_seconds,
) -> Array[@action.PromptToolDefinition] {
  let out : Array[@action.PromptToolDefinition] = []
  for name in builtin_tool_names {
    if names.contains(name) {
      match builtin_tool_definition(name, shell_default_timeout_seconds~) {
        Some(definition) => out.push(definition)
        None => ()
      }
    }
  }
  out
}

///|
/// 一个工具的完整定义（名字 / 描述 / JSON schema 文本）。
///
/// `parameters` 是 JSON 文本：provider 原样塞进请求体的 `function.parameters`。
pub fn builtin_tool_definition(
  name : String,
  shell_default_timeout_seconds~ : Int32 = default_shell_timeout_seconds,
) -> @action.PromptToolDefinition? {
  match name {
    "read" =>
      Some({
        name: "read",
        description: "Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.",
        parameters: read_parameters(),
      })
    "write" =>
      Some({
        name: "write",
        description: "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.",
        parameters: write_parameters(),
      })
    "edit" =>
      Some({
        name: "edit",
        description: "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes.",
        parameters: edit_parameters(),
      })
    "bash" =>
      Some({
        name: "bash",
        description: "Execute a bash command in the current working directory. Returns stdout and stderr. Output over 50KB or 2000 lines is truncated to its first and last lines; the full output is saved to a temp file. Commands time out after " + shell_default_timeout_seconds.to_string() + "s by default (settings.json shell.defaultTimeoutSeconds); pass timeout to change it per call. Background jobs started with & keep running after the call returns and their output keeps going to the same output file (use nohup or setsid if they must survive the terminal closing).",
        parameters: shell_parameters(shell_default_timeout_seconds~),
      })
    "powershell" =>
      Some({
        name: "powershell",
        description: "Execute a PowerShell command in the current working directory. Returns stdout and stderr. Output over 50KB or 2000 lines is truncated to its first and last lines; the full output is saved to a temp file. Commands time out after " + shell_default_timeout_seconds.to_string() + "s by default (settings.json shell.defaultTimeoutSeconds); pass timeout to change it per call. Background jobs started with & keep running after the call returns and their output keeps going to the same output file (use Start-Process if they must outlive the console).",
        parameters: shell_parameters(shell_default_timeout_seconds~),
      })
    "grep" =>
      Some({
        name: "grep",
        description: "Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to 100 matches or 50KB (whichever is hit first). Long lines are truncated to 500 chars.",
        parameters: grep_parameters(),
      })
    "find" =>
      Some({
        name: "find",
        description: "Search for files by glob pattern. Returns matching file paths relative to the search directory. Respects .gitignore. Output is truncated to 1000 results or 50KB (whichever is hit first).",
        parameters: find_parameters(),
      })
    "ls" =>
      Some({
        name: "ls",
        description: "List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to 500 entries or 50KB (whichever is hit first).",
        parameters: ls_parameters(),
      })
    _ => None
  }
}

///|
/// system prompt 里的一行摘要（pi 的 `promptSnippet`）。
pub fn prompt_snippet(name : String) -> String? {
  match name {
    "read" => Some("Read file contents")
    "write" => Some("Create or overwrite files")
    "edit" =>
      Some(
        "Make precise file edits with exact text replacement, including multiple disjoint edits in one call",
      )
    "bash" => Some("Execute bash commands (ls, grep, find, etc.)")
    "powershell" => Some("Execute PowerShell commands")
    "grep" => Some("Search file contents for patterns (respects .gitignore)")
    "find" => Some("Find files by glob pattern (respects .gitignore)")
    "ls" => Some("List directory contents")
    _ => None
  }
}

///|
/// system prompt 里的使用提示（pi 的 `promptGuidelines`）。
pub fn prompt_guidelines(name : String) -> Array[String] {
  match name {
    "read" => ["Use read to examine files instead of cat or sed."]
    "write" => ["Use write only for new files or complete rewrites."]
    "edit" =>
      [
        "Use edit for precise changes (edits[].oldText must match exactly).", "When changing multiple separate locations in one file, use one edit call with multiple entries in edits[] instead of multiple edit calls.",
        "Each edits[].oldText is matched against the original file, not after earlier edits are applied. Do not emit overlapping or nested edits. Merge nearby changes into one edit.",
        "Keep edits[].oldText as small as possible while still being unique in the file. Do not pad with large unchanged regions.",
      ]
    "bash" =>
      [
        "You can inspect PI_* environment variables for current model and session details.",
        "If PI_MOON_SESSION is set, it points to this conversation's session file (JSONL, the single source of truth). Inspect your own session with: \"$PI_MOON_BIN\" session get (intermediate JSON; each entry carries ref:{line,op,index} pointing at that file). Filter with session get --jsonpath '<expr>' — JSONPath subset (.name, [n], slices, [*], unions, [?(@.k==v)], !; evaluated against the whole transcript {session,file,model,entries}; prints the matched nodes as a JSON array, 0 → []), e.g. 'entries[?(@.ref.line==12)].message.content[*].text'.",
        "PI_MOON_SESSION points at this session's file — omit --session and session get/patch read it; pass --session <file|id> only to inspect another session.",
        "Edit your own session append-only with: \"$PI_MOON_BIN\" session patch --json '<patch>' where patch is {\"target\":{\"line\":N,\"index\":K},\"action\":\"replace|delete|insert_after\",\"message\":{...}} or {\"ops\":[...]}; combine call+result removal into one ops array. Targets must come from a fresh session get.",
        "Field-level edits: add \"path\":\"/content/0/text\" (JSON Pointer) plus \"value\" to a patch op — replace/insert_after require value, delete forbids it, path and message are mutually exclusive, /role is rejected. Field ops land as whole-message replace with a field audit; same fresh-session-get rule applies.",
        "patch validates integrity before writing and prints a JSON verdict. On failure (exit 1) do not blindly retry: if the JSON says written:true the file already changed — run session get first.",
      ]
    "powershell" =>
      [
        "You can inspect PI_* environment variables for current model and session details.",
        "If PI_MOON_SESSION is set, inspect and edit your own session file (JSONL) with: $env:PI_MOON_BIN session get and $env:PI_MOON_BIN session patch (see the bash guideline for the patch JSON shape; same rules apply). PI_MOON_SESSION points at this session's file — omit --session and both commands read it; pass --session <file|id> only to inspect another session.",
      ]
    _ => []
  }
}

///|
fn read_parameters() -> String {
  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to read (relative or absolute)\"},\"offset\":{\"type\":\"number\",\"description\":\"Line number to start reading from (1-indexed)\"},\"limit\":{\"type\":\"number\",\"description\":\"Maximum number of lines to read\"}},\"required\":[\"path\"]}"
}

///|
fn write_parameters() -> String {
  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to write (relative or absolute)\"},\"content\":{\"type\":\"string\",\"description\":\"Content to write to the file\"}},\"required\":[\"path\",\"content\"]}"
}

///|
fn edit_parameters() -> String {
  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Path to the file to edit (relative or absolute)\"},\"edits\":{\"type\":\"array\",\"description\":\"One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead.\",\"items\":{\"type\":\"object\",\"properties\":{\"oldText\":{\"type\":\"string\",\"description\":\"Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call.\"},\"newText\":{\"type\":\"string\",\"description\":\"Replacement text for this targeted edit.\"}},\"required\":[\"oldText\",\"newText\"]}}},\"required\":[\"path\",\"edits\"]}"
}

///|
fn shell_parameters(
  shell_default_timeout_seconds~ : Int32 = default_shell_timeout_seconds,
) -> String {
  "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute\"},\"timeout\":{\"type\":\"number\",\"description\":\"Timeout in seconds (default " + shell_default_timeout_seconds.to_string() + "; omit to use the default)\"}},\"required\":[\"command\"]}"
}

///|
fn grep_parameters() -> String {
  "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Search pattern (regex or literal string)\"},\"path\":{\"type\":\"string\",\"description\":\"Directory or file to search (default: current directory)\"},\"glob\":{\"type\":\"string\",\"description\":\"Filter files by glob pattern, e.g. '*.ts' or '**/*.spec.ts'\"},\"ignoreCase\":{\"type\":\"boolean\",\"description\":\"Case-insensitive search (default: false)\"},\"literal\":{\"type\":\"boolean\",\"description\":\"Treat pattern as literal string instead of regex (default: false)\"},\"context\":{\"type\":\"number\",\"description\":\"Number of lines to show before and after each match (default: 0)\"},\"limit\":{\"type\":\"number\",\"description\":\"Maximum number of matches to return (default: 100)\"}},\"required\":[\"pattern\"]}"
}

///|
fn find_parameters() -> String {
  "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Glob pattern to match files, e.g. '*.ts', '**/*.json', or 'src/**/*.spec.ts'\"},\"path\":{\"type\":\"string\",\"description\":\"Directory to search in (default: current directory)\"},\"limit\":{\"type\":\"number\",\"description\":\"Maximum number of results (default: 1000)\"}},\"required\":[\"pattern\"]}"
}

///|
fn ls_parameters() -> String {
  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Directory to list (default: current directory)\"},\"limit\":{\"type\":\"number\",\"description\":\"Maximum number of entries to return (default: 500)\"}}}"
}
