// 文件系统：native 侧就是 moonbitlang/async/fs 的薄包装。

///|
pub async fn read_bytes(path : String) -> Bytes raise SysError {
  let data = @fs.read_file(path) catch {
    err => raise SysError(err.to_string())
  }
  data.binary()
}

///|
pub async fn read_text(path : String) -> String raise SysError {
  let data = @fs.read_file(path) catch {
    err => raise SysError(err.to_string())
  }
  data.text() catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub async fn write_text(
  path : String,
  content : String,
  append? : Bool = false,
) -> Unit raise SysError {
  let create_mode = if append { @fs.OpenOrCreate } else { @fs.CreateOrTruncate }
  @fs.write_file(path, content, append~, create_mode~) catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub async fn write_bytes(path : String, content : Bytes) -> Unit raise SysError {
  @fs.write_file(path, content, create_mode=@fs.CreateOrTruncate) catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub async fn exists(path : String) -> Bool raise SysError {
  @fs.exists(path) catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub async fn kind(path : String) -> Kind raise SysError {
  let kind = @fs.kind(path) catch {
    err => raise SysError(err.to_string())
  }
  match kind {
    @fs.Regular => Regular
    @fs.Directory => Directory
    _ => Other
  }
}

///|
pub async fn readdir(
  path : String,
  include_hidden? : Bool = true,
) -> Array[String] raise SysError {
  @fs.readdir(path, include_hidden~) catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub async fn mkdir_p(path : String) -> Unit raise SysError {
  // `mkdir -p` 的语义：目录已经在那儿不算错。`@fs.mkdir(recursive=true)` 在
  // 目标是已存在的目录时仍然报 EEXIST；新版 @fs.exists 对目录还可能返回
  // false —— 所以两条防线都要：先问一次，mkdir 报 EEXIST / File exists 时
  // 也当作成功（这正是 mkdir -p 的定义，不依赖任何一版 @fs 的怪癖）。
  let exists = @fs.exists(path) catch { _ => false }
  if exists {
    return
  }
  @fs.mkdir(path, recursive=true) catch {
    err => {
      let text = err.to_string()
      if text.contains("EEXIST") || text.contains("File exists") {
        return
      }
      raise SysError(text)
    }
  }
}

///|
pub async fn tmpdir(prefix : String) -> String raise SysError {
  @fs.tmpdir(prefix~) catch {
    err => raise SysError(err.to_string())
  }
}

///|
/// 修改时间（Unix **毫秒**）。Web UI 侧栏按它排序、显示。
///
/// `@fs.mtime` 返回的是 `(秒, 纳秒)`（见 moonbitlang/async/fs/utils.mbt），以前
/// 直接把秒当毫秒用 → Web UI 侧栏所有会话的 time 都是 1970 年（R4 m-4）。
pub async fn mtime(path : String) -> Int64 raise SysError {
  let (seconds, nanos) = @fs.mtime(path) catch {
    err => raise SysError(err.to_string())
  }
  seconds * 1000L + nanos.to_int64() / 1000000L
}

///|
pub async fn file_size(path : String) -> Int64 raise SysError {
  @fs.file_size(path) catch {
    err => raise SysError(err.to_string())
  }
}

///|
/// 递归删目录（测试清理用）。
pub async fn remove_dir(path : String) -> Unit raise SysError {
  @fs.rmdir(path, recursive=true) catch {
    err => raise SysError(err.to_string())
  }
}

///|
/// 解析后的自身可执行路径（注入 `PI_MOON_BIN` 用，R4 m-2）：
///
/// 1. argv[0] 含 `/` → 原样（调用方给了路径；开发态 `moon run` / 绝对路径都走这）；
/// 2. 裸名字（`pi-moon`、按 PATH 启动）→ 在 `PATH` 上找存在且可执行的，解析成绝对
///    路径（相对路径在 bash 里 `cd` 之后就失效）；
/// 3. 都没有 → 空串（调用方不设环境变量，与旧行为一致）。
pub async fn self_exe_path_resolved() -> String {
  let raw = @env.args()
  let skip = args_skip()
  let argv0 = if skip >= 1 && skip <= raw.length() {
    raw[skip - 1]
  } else {
    ""
  }
  let direct = self_exe_path_from_argv0(argv0)
  if !direct.is_empty() {
    // R5-m5：相对路径（如 `./pi-moon`）也要解析成绝对路径 —— 模型 cd 走以后
    // `"$PI_MOON_BIN"` 才不会失效。解析失败（文件被移走等）退回原样。
    return @fs.realpath(direct) catch { _ => direct }
  }
  if argv0.is_empty() {
    return ""
  }
  let candidates = path_candidates(argv0, @env.get_env_var("PATH"))
  let mut hit : String? = None
  for candidate in candidates {
    let exists = @fs.exists(candidate) catch { _ => false }
    if exists && (@fs.can_execute(candidate) catch { _ => false }) {
      hit = Some(candidate)
      break
    }
  }
  match hit {
    Some(candidate) => @fs.realpath(candidate) catch { _ => candidate }
    None => ""
  }
}

///|
/// 路径的规范绝对路径（解析符号链接 / `.` / `..`）。失败退回原样 ——
/// 判重键拿不到规范路径时调用方退回词法路径（R5-m6）。
pub async fn realpath(path : String) -> String {
  @fs.realpath(path) catch { _ => path }
}
