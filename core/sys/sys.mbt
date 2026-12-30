// 两端共用的形状。这里不碰任何平台 API —— 具体的 read/write/spawn 在
// `*_native.mbt` / `*_js.mbt` 里各写一遍。

///|
/// 文件种类：上层只按「文件 / 目录 / 其它」分流，所以只留三类。
pub(all) enum Kind {
  Regular
  Directory
  Other
} derive(Eq, Debug)

///|
/// 平台层的统一错误：native 把 async 的 IOError / ProcessError 折成一句文本，
/// js 把 Node 抛出的异常折成同一形状。上层只关心「失败 + 原因」。
pub suberror SysError {
  SysError(String)
}

///|
pub fn SysError::to_string(self : SysError) -> String {
  let SysError(message) = self
  message
}

///|
/// 用户真正敲的那几个参数。两端 argv 形状不同：native 只有可执行文件占位，
/// node 前面还多一个解释器路径，差量由 `args_skip()` 给出。
pub fn cli_args() -> Array[String] {
  let raw = @env.args()
  let args : Array[String] = []
  for index in args_skip()..<raw.length() {
    args.push(raw[index])
  }
  args
}

///|
/// argv[0] → 可执行路径（纯函数，两端同码）：含 `/` 说明调用方已经给了
/// 路径（相对或绝对），原样用；裸名字（`pi-moon`、`pi-moon.exe`）返回空串，
/// 由调用方按 PATH 解析。
pub fn self_exe_path_from_argv0(argv0 : String) -> String {
  if argv0.is_empty() {
    return ""
  }
  if argv0.contains("/") || argv0.contains("\\") {
    argv0
  } else {
    ""
  }
}

///|
/// 裸名字在 PATH 上的候选路径列表（纯函数，两端同码），按 PATH 顺序。空 PATH 段
/// 当当前目录。平台层逐个 `exists && can_execute`，取第一个 —— 文件检查是
/// async 且两端实现不同，所以这里只出候选。
///
/// R4 m-2：按 PATH 裸名字启动时 `PI_MOON_BIN` 以前是空的，prompt 里的
/// `"$PI_MOON_BIN" session get` 直接 command not found。
///
/// R5-m5：Windows 的 PATH 用 `;` 分隔（盘符 `C:` 自带冒号，按 `:` 切会把
/// `C:\Windows\System32;C:\Tools` 切碎）。启发式：串里含 `;` 按 Windows
/// 口径（`;` 分隔、段内含 `\\` 用 `\\` 拼名字），否则按 Unix（`:` 分隔）。
pub fn path_candidates(name : String, path_env : String?) -> Array[String] {
  let out : Array[String] = []
  if name.is_empty() {
    return out
  }
  let path = match path_env {
    Some(value) => value
    None => return out
  }
  if path.is_empty() {
    return out
  }
  let windows_style = looks_like_windows_path(path)
  let separator = if windows_style { ";" } else { ":" }
  for segment in path.split(separator).collect() {
    let dir = if segment.is_empty() { "." } else { segment.to_string() }
    let joiner = if windows_style && dir.contains("\\") { "\\" } else { "/" }
    out.push(dir + joiner + name)
  }
  out
}

///|
/// PATH 是否 Windows 口径：首个**非空** `;` 段以盘符开头（`^[A-Za-z]:`）。
///
/// R6-m1：以前「含 `;` 即 Windows」有两个边界 —— Windows 单段 PATH（无 `;`，
/// 如 `C:\\Windows\\System32`）被 `:` 切碎；Unix 目录名含 `;`（如
/// `/opt/a;b:/usr/bin`）被误判 Windows。改用盘符判定：冒号在 Windows PATH
/// 里出现在盘符位置（段首），Unix PATH 首段不可能是盘符。只看首段 —— 后续
/// 「段」在 Unix 口径里可能是目录名里的 `;` 切出来的假段（`/opt/a;b:` 切出
/// 形似盘符的 `b:`），不能拿来定口径；空首段（`;C:\x`）跳过继续看。
fn looks_like_windows_path(path : String) -> Bool {
  let mut judged = false
  let mut windows = false
  for segment in path.split(";").collect() {
    if judged || segment.is_empty() {
      continue
    }
    judged = true
    if segment.length() >= 2 {
      let first = segment[0]
      let letter = (first >= 'A' && first <= 'Z') || (first >= 'a' && first <= 'z')
      windows = letter && segment[1] == ':'
    }
  }
  windows
}

///|
/// 毫秒时间戳，与 native 的 `@env.now()` 同一口径。
pub fn now() -> Int64 {
  @env.now().reinterpret_as_int64()
}

///|
/// 读文本，非法 UTF-8 用替换字符顶上（轨迹 / 技能里有用不到严格校验的地方）。
pub async fn read_text_lossy(path : String) -> String raise SysError {
  let bytes = read_bytes(path) catch { err => raise err }
  @utf8.decode_lossy(bytes)
}

///|
/// 一次性命令的捕获结果（替代 `@shell.Cmd(..).output()`）。
pub(all) struct Capture {
  code : Int
  out : String
  err : String
}

///|
pub fn Capture::exit_code(self : Capture) -> Int {
  self.code
}

///|
pub fn Capture::stdout(self : Capture) -> String {
  self.out
}

///|
pub fn Capture::stderr(self : Capture) -> String {
  self.err
}
