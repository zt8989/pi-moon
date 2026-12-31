// 文件系统：js 侧直接调 Node 的 fs。
//
// Node 抛出的异常不能穿过 extern 边界（会打断 async 驱动器），所以每个 extern
// 都自己 try/catch，把原因写进 `globalThis.__pi_moon_error`，由 `raise_pending_error()` 取出来
// 变回 MoonBit 错误。

///|
extern "js" fn js_take_error() -> String =
  #| () => {
  #|   const e = globalThis.__pi_moon_error || ''
  #|   globalThis.__pi_moon_error = ''
  #|   return e
  #| }

///|
fn raise_pending_error() -> Unit raise SysError {
  let error = js_take_error()
  if !error.is_empty() {
    raise SysError(error)
  }
}

///|
extern "js" fn js_read_text(path : String) -> String =
  #| (path) => {
  #|   try { return require('node:fs').readFileSync(path, 'utf8') }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return '' }
  #| }

///|
extern "js" fn js_read_bytes(path : String) -> Bytes =
  #| (path) => {
  #|   try { return new Uint8Array(require('node:fs').readFileSync(path)) }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return new Uint8Array(0) }
  #| }

///|
extern "js" fn js_write_text(
  path : String,
  content : String,
  append : Bool,
) -> Unit =
  #| (path, content, append) => {
  #|   try {
  #|     const fs = require('node:fs')
  #|     if (append) { fs.appendFileSync(path, content, 'utf8') }
  #|     else { fs.writeFileSync(path, content, 'utf8') }
  #|   } catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e) }
  #| }

///|
extern "js" fn js_write_bytes(path : String, content : Bytes) -> Unit =
  #| (path, content) => {
  #|   try { require('node:fs').writeFileSync(path, content) }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e) }
  #| }

///|
extern "js" fn js_exists(path : String) -> Bool =
  #| (path) => require('node:fs').existsSync(path)

///|
extern "js" fn js_kind(path : String) -> Int =
  #| (path) => {
  #|   try {
  #|     const st = require('node:fs').statSync(path)
  #|     if (st.isFile()) { return 1 }
  #|     if (st.isDirectory()) { return 2 }
  #|     return 0
  #|   } catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return 0 }
  #| }

///|
extern "js" fn js_readdir(path : String, include_hidden : Bool) -> Array[String] =
  #| (path, include_hidden) => {
  #|   try {
  #|     const names = require('node:fs').readdirSync(path).map(String)
  #|     const picked = include_hidden ? names : names.filter((n) => !n.startsWith('.'))
  #|     // MoonBit 的 Array 在 js 后端是 { buf, len } 包装对象：返回裸 JS 数组
  #|     // 会让 MoonBit 侧读到 undefined（#68 的同一类 FFI 口径问题）。
  #|     return { buf: picked, len: picked.length }
  #|   } catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return { buf: [], len: 0 } }
  #| }

///|
extern "js" fn js_mkdir_p(path : String) -> Unit =
  #| (path) => {
  #|   try { require('node:fs').mkdirSync(path, { recursive: true }) }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e) }
  #| }

///|
extern "js" fn js_tmpdir(prefix : String) -> String =
  #| (prefix) => {
  #|   try {
  #|     const fs = require('node:fs')
  #|     const os = require('node:os')
  #|     const path = require('node:path')
  #|     return fs.mkdtempSync(path.join(os.tmpdir(), prefix + '-'))
  #|   } catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return '' }
  #| }

///|
pub async fn read_bytes(path : String) -> Bytes raise SysError {
  let bytes = js_read_bytes(path)
  raise_pending_error()
  bytes
}

///|
pub async fn read_text(path : String) -> String raise SysError {
  let text = js_read_text(path)
  raise_pending_error()
  text
}

///|
pub async fn write_text(
  path : String,
  content : String,
  append? : Bool = false,
) -> Unit raise SysError {
  js_write_text(path, content, append)
  raise_pending_error()
}

///|
pub async fn write_bytes(path : String, content : Bytes) -> Unit raise SysError {
  js_write_bytes(path, content)
  raise_pending_error()
}

///|
pub async fn exists(path : String) -> Bool raise SysError {
  js_exists(path)
}

///|
pub async fn kind(path : String) -> Kind raise SysError {
  let kind = js_kind(path)
  raise_pending_error()
  if kind == 1 {
    Regular
  } else if kind == 2 {
    Directory
  } else {
    Other
  }
}

///|
pub async fn readdir(
  path : String,
  include_hidden? : Bool = true,
) -> Array[String] raise SysError {
  let names = js_readdir(path, include_hidden)
  raise_pending_error()
  names
}

///|
pub async fn mkdir_p(path : String) -> Unit raise SysError {
  js_mkdir_p(path)
  raise_pending_error()
}

///|
pub async fn tmpdir(prefix : String) -> String raise SysError {
  let path = js_tmpdir(prefix)
  raise_pending_error()
  path
}

///|
extern "js" fn js_mtime(path : String) -> Int64 =
  #| (path) => {
  #|   try { return BigInt(Math.floor(require('node:fs').statSync(path).mtimeMs)) }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return 0n }
  #| }

///|
extern "js" fn js_file_size(path : String) -> Int64 =
  #| (path) => {
  #|   try { return BigInt(require('node:fs').statSync(path).size) }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e); return 0n }
  #| }

///|
pub async fn mtime(path : String) -> Int64 raise SysError {
  let value = js_mtime(path)
  raise_pending_error()
  value
}

///|
pub async fn file_size(path : String) -> Int64 raise SysError {
  let value = js_file_size(path)
  raise_pending_error()
  value
}

///|
extern "js" fn js_remove_dir(path : String) -> Unit =
  #| (path) => {
  #|   try { require('node:fs').rmSync(path, { recursive: true, force: true }) }
  #|   catch (e) { globalThis.__pi_moon_error = String((e && e.message) || e) }
  #| }

///|
pub async fn remove_dir(path : String) -> Unit raise SysError {
  js_remove_dir(path)
  raise_pending_error()
}

///|
extern "js" fn js_can_execute(path : String) -> Bool =
  #| (path) => {
  #|   try { require('node:fs').accessSync(path, require('node:fs').constants.X_OK); return true }
  #|   catch (e) { return false }
  #| }

///|
extern "js" fn js_realpath(path : String) -> String =
  #| (path) => {
  #|   try { return require('node:fs').realpathSync(path) }
  #|   catch (e) { return path }
  #| }

///|
/// 路径的规范绝对路径（解析符号链接 / `.` / `..`）。失败退回原样 ——
/// 判重键拿不到规范路径时调用方退回词法路径（R5-m6）。
pub async fn realpath(path : String) -> String {
  js_realpath(path)
}

///|
/// 解析后的自身可执行路径（注入 `PI_MOON_BIN` 用，R4 m-2）：
/// argv[0] 含 `/` 原样；裸名字在 `PATH` 上找（存在 + 可执行）并解析成绝对路径；
/// 都没有返回空串。与 native 同一语义。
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
    // R5-m5：相对路径（如 `./pi-moon`）也要解析成绝对路径；失败退回原样。
    return js_realpath(direct)
  }
  if argv0.is_empty() {
    return ""
  }
  let candidates = path_candidates(argv0, @env.get_env_var("PATH"))
  let mut hit : String? = None
  for candidate in candidates {
    if js_exists(candidate) && js_can_execute(candidate) {
      hit = Some(candidate)
      break
    }
  }
  match hit {
    Some(candidate) => js_realpath(candidate)
    None => ""
  }
}
