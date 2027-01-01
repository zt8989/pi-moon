// 子进程：js 侧用 Node 的 child_process。
//
// 形状与 native 一致：`read_from_process()` 拿一根（逻辑上的）管道，
// `spawn` 把子进程的 stdout / stderr 都接到它上面，`read_some` 逐块读，
// `wait` 拿退出码。取消（Esc）靠 abort signal：监听器里 kill 子进程并把
// 等待者拒掉，于是 `@async` 的取消语义在两端一致。

///|
#external
pub type JsPipe

///|
pub struct OutputPipe {
  pipe : JsPipe
}

///|
extern "js" fn js_pipe_new() -> JsPipe =
  #| () => ({ queue: [], done: false, waiters: [], child: null, code: -1 })

///|
extern "js" fn js_spawn(
  pipe : JsPipe,
  stdin_slot : JsPipe,
  program : String,
  args_json : String,
  extra_env : String,
  cwd : String,
) -> String =
  #| (pipe, stdinSlot, program, argsJson, extraEnv, cwd) => {
  #|   try {
  #|     // MoonBit 的 Array 在 js 后端是 { buf, len } 包装对象，不能直接给 node 的
  #|     // spawn（会被当成空参数列表 → bash 交互模式等 stdin → 工具无限挂死，
  #|     // #68）。args 跨 FFI 用 JSON 字符串，在这里还原成真数组。
  #|     const args = JSON.parse(argsJson)
  #|     if (!Array.isArray(args)) { throw new Error('args_json is not an array') }
  #|     const { spawn } = require('node:child_process')
  #|     const env = Object.assign({}, process.env,
  #|       extraEnv ? JSON.parse(extraEnv) : {})
  #|     const child = spawn(program, args, {
  #|       cwd: cwd && cwd.length > 0 ? cwd : process.cwd(),
  #|       env,
  #|       stdio: ['pipe', 'pipe', 'pipe'],
  #|     })
  #|     pipe.child = child
  #|     if (stdinSlot) { stdinSlot.child = child }
  #|     const push = (chunk) => {
  #|       const w = pipe.waiters.shift()
  #|       if (w) { w.resolve(chunk) } else { pipe.queue.push(chunk) }
  #|     }
  #|     child.stdout.on('data', (d) => push(new Uint8Array(d)))
  #|     child.stderr.on('data', (d) => push(new Uint8Array(d)))
  #|     child.on('error', (e) => {
  #|       globalThis.__pi_moon_error = String((e && e.message) || e)
  #|       pipe.done = true
  #|       pipe.code = -1
  #|       while (pipe.waiters.length > 0) {
  #|         pipe.waiters.shift().resolve(new Uint8Array(0))
  #|       }
  #|       if (pipe.codeWaiter) { pipe.codeWaiter(pipe.code); pipe.codeWaiter = null }
  #|     })
  #|     child.on('close', (code) => {
  #|       pipe.done = true
  #|       pipe.code = (code === null || code === undefined) ? -1 : code
  #|       while (pipe.waiters.length > 0) {
  #|         pipe.waiters.shift().resolve(new Uint8Array(0))
  #|       }
  #|       if (pipe.codeWaiter) { pipe.codeWaiter(pipe.code); pipe.codeWaiter = null }
  #|     })
  #|     return ''
  #|   } catch (e) { return String((e && e.message) || e) }
  #| }

///|
extern "js" fn js_next(
  pipe : JsPipe,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[Bytes] =
  #| (pipe, signal) => new Promise((resolve, reject) => {
  #|   if (pipe.queue.length > 0) { resolve(pipe.queue.shift()); return }
  #|   if (pipe.done) { resolve(new Uint8Array(0)); return }
  #|   const w = { resolve, reject }
  #|   pipe.waiters.push(w)
  #|   signal.addEventListener('abort', () => {
  #|     const i = pipe.waiters.indexOf(w)
  #|     if (i >= 0) { pipe.waiters.splice(i, 1) }
  #|     try { if (pipe.child) { pipe.child.kill() } } catch (e) {}
  #|     const err = new Error('aborted')
  #|     err.name = 'AbortError'
  #|     reject(err)
  #|   }, { once: true })
  #| })

///|
extern "js" fn js_wait(pipe : JsPipe) -> @js_async.Promise[Int] =
  #| (pipe) => new Promise((resolve) => {
  #|   if (pipe.done) { resolve(pipe.code) } else { pipe.codeWaiter = resolve }
  #| })

///|
extern "js" fn js_kill(pipe : JsPipe) -> Unit =
  #| (pipe) => { try { if (pipe.child) { pipe.child.kill() } } catch (e) {} }

///|
extern "js" fn js_capture(
  program : String,
  args_json : String,
  extra_env : String,
  cwd : String,
  timeout_ms : Int,
) -> @js_async.Promise[String] =
  #| (program, argsJson, extraEnv, cwd, timeout_ms) => new Promise((resolve) => {
  #|   // 结果跨 FFI 也是 JSON 字符串：MoonBit 的 Array 在 js 后端是 { buf, len }
  #|   // 包装，裸 JS 数组 resolve 回去会让 run_capture 直接 panic（#68 同类
  #|   // 第三处，评审 d1d3232 M-A）。三元组 [code, out, err] 按 JSON 往返。
  #|   const done = (code, out, err) =>
  #|     resolve(JSON.stringify([String(code), out, err]))
  #|   try {
  #|     // 同 js_spawn：args 跨 FFI 用 JSON 字符串（#68）。
  #|     const args = JSON.parse(argsJson)
  #|     if (!Array.isArray(args)) { throw new Error('args_json is not an array') }
  #|     const { spawn } = require('node:child_process')
  #|     const env = Object.assign({}, process.env,
  #|       extraEnv ? JSON.parse(extraEnv) : {})
  #|     const child = spawn(program, args, {
  #|       cwd: cwd && cwd.length > 0 ? cwd : process.cwd(),
  #|       env,
  #|       stdio: ['pipe', 'pipe', 'pipe'],
  #|     })
  #|     const out_chunks = []
  #|     const err_chunks = []
  #|     let settled = false
  #|     const finish = (code, err) => {
  #|       if (settled) { return }
  #|       settled = true
  #|       done(
  #|         code,
  #|         Buffer.concat(out_chunks).toString('utf8'),
  #|         err || Buffer.concat(err_chunks).toString('utf8'),
  #|       )
  #|     }
  #|     child.stdout.on('data', (d) => out_chunks.push(d))
  #|     child.stderr.on('data', (d) => err_chunks.push(d))
  #|     child.on('error', (e) => finish(-1, String((e && e.message) || e)))
  #|     child.on('close', (code) => finish((code === null || code === undefined) ? -1 : code, ''))
  #|     if (timeout_ms > 0) {
  #|       setTimeout(() => {
  #|         if (settled) { return }
  #|         try { child.kill() } catch (e) {}
  #|         finish(-1, 'timeout')
  #|       }, timeout_ms)
  #|     }
  #|   } catch (e) { done(-1, '', String((e && e.message) || e)) }
  #| })

///|
fn env_json(extra_env : Map[String, String]) -> String {
  if extra_env.is_empty() {
    return ""
  }
  let object : Map[String, Json] = Map([])
  for key, value in extra_env {
    object[key] = Json::string(value)
  }
  Json::object(object).stringify()
}

///|
/// 子进程参数跨 FFI 的口径：MoonBit 的 Array 在 js 后端是 `{ buf, len }`
/// 包装对象，直接给 node 的 `spawn` 会被当成空参数列表（bash 交互模式等
/// stdin → 工具无限挂死，#68）。所以与 `env_json` 同一套口径：跨 FFI 传
/// JSON 字符串，js 侧 `JSON.parse` 还原成真数组。
fn args_json(args : Array[String]) -> String {
  let items : Array[Json] = []
  for arg in args {
    items.push(Json::string(arg))
  }
  Json::array(items).stringify()
}

///|
fn parse_int(text : String) -> Int {
  let mut sign = 1
  let mut index = 0
  if text.length() > 0 && text[0] == '-' {
    sign = -1
    index = 1
  }
  let mut value = 0
  while index < text.length() {
    let c = text[index]
    if c < '0' || c > '9' {
      break
    }
    value = value * 10 + (c.to_int() - 48)
    index = index + 1
  }
  value * sign
}

///|
pub async fn read_from_process() -> OutputPipe raise SysError {
  { pipe: js_pipe_new() }
}

///|
pub async fn OutputPipe::read_some(
  self : OutputPipe,
  max_len? : Int = 8192,
) -> Bytes? raise {
  let _ = max_len
  // 不 catch：取消（Esc）要原样传出去，让 `@async` 的取消语义与 native 一致
  // （abort 监听器会在 errdefer 里 kill 子进程）。
  let chunk = @js_async.run_promise(signal => js_next(self.pipe, signal))
  raise_pending_error()
  if chunk.length() == 0 {
    None
  } else {
    Some(chunk)
  }
}

///|
pub fn OutputPipe::close(self : OutputPipe) -> Unit {
  js_kill(self.pipe)
}

///|
pub struct Process {
  pipe : JsPipe
}

///|
pub fn Process::cancel(self : Process) -> Unit {
  js_kill(self.pipe)
}

///|
/// 子进程的 stdin。js 侧没有真正的 fd：写的是 node 的 `child.stdin`。
pub(all) struct InputPipe {
  pipe : JsPipe
}

///|
pub async fn write_to_process() -> InputPipe raise SysError {
  { pipe: js_pipe_new() }
}

///|
extern "js" fn js_write_stdin(pipe : JsPipe, data : String) -> String =
  #| (pipe, data) => {
  #|   try {
  #|     if (!pipe.child || !pipe.child.stdin) { return 'stdin 不可用' }
  #|     pipe.child.stdin.write(data)
  #|     return ''
  #|   } catch (e) { return String((e && e.message) || e) }
  #| }

///|
pub async fn InputPipe::write(self : InputPipe, data : String) -> Unit raise SysError {
  let error = js_write_stdin(self.pipe, data)
  if !error.is_empty() {
    raise SysError(error)
  }
}

///|
/// stdin 收尾：`end()` 让宿主的读循环看到 EOF（关掉之后 `write` 不再有效）。
extern "js" fn js_stdin_end(pipe : JsPipe) -> Unit =
  #| (pipe) => { try { if (pipe.child && pipe.child.stdin) { pipe.child.stdin.end() } } catch (e) {} }

///|
pub fn InputPipe::close(self : InputPipe) -> Unit {
  js_stdin_end(self.pipe)
}

///|
pub async fn[X] spawn(
  group : @async.TaskGroup[X],
  program : String,
  args : Array[String],
  extra_env? : Map[String, String] = Map([]),
  pipe? : OutputPipe,
  stdin? : InputPipe,
  cwd? : String = ".",
) -> Process raise SysError {
  let _ = group
  let pipe = match pipe {
    Some(pipe) => pipe
    None => { pipe: js_pipe_new() }
  }
  // js 侧 stdout/stderr 走一根队列，stdin 写的是同一个 child 的 stdin：
  // 把 child 也挂到 stdin 的槽上，`InputPipe::write` 才有东西可写。
  let stdin_slot = match stdin {
    Some(stdin) => stdin.pipe
    None => js_pipe_new()
  }
  let error = js_spawn(
    pipe.pipe,
    stdin_slot,
    program,
    args_json(args),
    env_json(extra_env),
    cwd,
  )
  if !error.is_empty() {
    raise SysError(error)
  }
  { pipe: pipe.pipe }
}

///|
pub async fn Process::wait(self : Process) -> Int {
  @js_async.Promise::wait(js_wait(self.pipe))
}

///|
/// 常驻子进程（扩展宿主）：形状与 native 一致。
pub(all) struct Session {
  stdin : InputPipe
  output : OutputPipe
}

///|
pub async fn spawn_session(
  program : String,
  args : Array[String],
  extra_env? : Map[String, String] = Map([]),
  cwd? : String = ".",
) -> Session raise SysError {
  let output : OutputPipe = { pipe: js_pipe_new() }
  let stdin : InputPipe = { pipe: js_pipe_new() }
  let error = js_spawn(
    output.pipe,
    stdin.pipe,
    program,
    args_json(args),
    env_json(extra_env),
    cwd,
  )
  if !error.is_empty() {
    raise SysError(error)
  }
  { stdin, output }
}

///|
pub fn Session::close(self : Session) -> Unit {
  self.stdin.close()
}

///|
pub async fn Session::write(self : Session, text : String) -> Unit raise SysError {
  self.stdin.write(text)
}

///|
///|
/// 读一块输出。错误类型故意留成泛型 `raise`：js 侧的 `OutputPipe::read_some`
/// 要把取消（即 Esc 的 abort）原样传出去，而那是异步取消错误，不是 `SysError`——
/// 在这里收窄成 `SysError` 就等于把取消变成普通错误（cancel 再也掐不断）。
pub async fn Session::read_some(
  self : Session,
  max_len? : Int = 8192,
) -> Bytes? raise {
  self.output.read_some(max_len~)
}

///|
pub async fn run_capture(
  program : String,
  args : Array[String],
  cwd? : String = ".",
  timeout_ms? : Int,
) -> Capture raise SysError {
  let timeout = match timeout_ms {
    Some(value) => value
    None => 0
  }
  let raw = @js_async.Promise::wait(
    js_capture(program, args_json(args), env_json(Map([])), cwd, timeout),
  ) catch {
    err => raise SysError(err.to_string())
  }
  // 结果是 JSON 三元组 [code, out, err]（见 js_capture 的注释：裸数组不能
  // 跨 FFI，#68）。
  let parsed : Json = @json.parse(raw) catch {
    _ => raise SysError("run_capture: invalid result payload")
  }
  let triple = match parsed {
    Array(items) => items
    _ => raise SysError("run_capture: result is not an array")
  }
  fn text_at(index : Int) -> String {
    match triple.get(index) {
      Some(Json::String(text)) => text
      _ => ""
    }
  }
  {
    code: parse_int(text_at(0)),
    out: text_at(1),
    err: text_at(2),
  }
}

// ─── shell 输出直写文件（与 proc_native.mbt 的同名 API 对齐）────────────────

///|
/// shell 输出目录（每进程一个）：native 侧同款缓存口径 —— `mkdtempSync`
/// 每次调用建新目录，必须缓存。
let shell_output_dir_cache : @ref.Ref[String?] = @ref.Ref(None)

///|
extern "js" fn js_mkdtemp(prefix : String) -> String =
  #| (prefix) => {
  #|   try {
  #|     const os = require('node:os')
  #|     const fs = require('node:fs')
  #|     const path = require('node:path')
  #|     return fs.mkdtempSync(path.join(os.tmpdir(), prefix + '-'))
  #|   } catch (e) { return '' }
  #| }

///|
pub async fn shell_output_dir() -> String raise SysError {
  match shell_output_dir_cache.val {
    Some(dir) => return dir
    None => ()
  }
  let dir = js_mkdtemp("pi-moon-bash")
  if dir.is_empty() {
    raise SysError("mkdtemp failed")
  }
  shell_output_dir_cache.val = Some(dir)
  dir
}

///|
/// spawn 一个 stdout / stderr 直写同一文件的子进程：`stdio: ['ignore', fd, fd]`
/// 同一 fd 给 stdout 与 stderr；fd 在 spawn 之后就关掉（子进程已持有自己的
/// 副本）。退出码走既有队列对象的 `'exit'` 事件 —— 进程终止即置码，不等
/// stdio 流关（后台孙进程握着 fd 也不拖）。
extern "js" fn js_spawn_to_file(
  pipe : JsPipe,
  program : String,
  args_json : String,
  extra_env : String,
  cwd : String,
  output_path : String,
) -> String =
  #| (pipe, program, argsJson, extraEnv, cwd, outputPath) => {
  #|   try {
  #|     const args = JSON.parse(argsJson)
  #|     if (!Array.isArray(args)) { throw new Error('args_json is not an array') }
  #|     const fs = require('node:fs')
  #|     const { spawn } = require('node:child_process')
  #|     const env = Object.assign({}, process.env,
  #|       extraEnv ? JSON.parse(extraEnv) : {})
  #|     const fd = fs.openSync(outputPath, 'w')
  #|     const child = spawn(program, args, {
  #|       cwd: cwd && cwd.length > 0 ? cwd : process.cwd(),
  #|       env,
  #|       stdio: ['ignore', fd, fd],
  #|     })
  #|     fs.closeSync(fd)
  #|     pipe.child = child
  #|     child.on('error', (e) => {
  #|       globalThis.__pi_moon_error = String((e && e.message) || e)
  #|       pipe.done = true
  #|       pipe.code = -1
  #|       if (pipe.codeWaiter) { pipe.codeWaiter(pipe.code); pipe.codeWaiter = null }
  #|     })
  #|     child.on('exit', (code) => {
  #|       pipe.done = true
  #|       pipe.code = (code === null || code === undefined) ? -1 : code
  #|       if (pipe.codeWaiter) { pipe.codeWaiter(pipe.code); pipe.codeWaiter = null }
  #|     })
  #|     return ''
  #|   } catch (e) { return String((e && e.message) || e) }
  #| }

///|
pub async fn[X] spawn_to_file(
  group : @async.TaskGroup[X],
  program : String,
  args : Array[String],
  extra_env? : Map[String, String] = Map([]),
  cwd? : String = ".",
  output_path~ : String,
) -> Process raise SysError {
  let _ = group
  let pipe = js_pipe_new()
  let error = js_spawn_to_file(
    pipe,
    program,
    args_json(args),
    env_json(extra_env),
    cwd,
    output_path,
  )
  if !error.is_empty() {
    raise SysError(error)
  }
  { pipe }
}

///|
/// 输出文件的增量读端（native 同形）：`openSync(path, 'r')` + 每次
/// `fstatSync(fd).size` + `readSync(fd, buf, 0, len, pos)`，offset 只在
/// 读到字节后推进。
pub(all) struct TailReader {
  fd : Int
  mut offset : Int64
}

///|
extern "js" fn js_tail_open(path : String) -> Int =
  #| (path) => {
  #|   try { return require('node:fs').openSync(path, 'r') } catch (e) { return -1 }
  #| }

///|
pub async fn TailReader::open(path : String) -> TailReader raise SysError {
  let fd = js_tail_open(path)
  if fd < 0 {
    raise SysError("open failed: " + path)
  }
  { fd, offset: 0L, }
}

///|
/// 读增量。与 `OutputPipe::read_some` 同一口径：不 catch，取消（Esc）原样
/// 传出去；文件错误也让上层决定怎么处理。
extern "js" fn js_tail_read(
  fd : Int,
  position : Double,
  max_len : Int,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[Bytes] =
  #| (fd, position, maxLen, signal) => new Promise((resolve, reject) => {
  #|   signal.addEventListener('abort', () => {
  #|     const err = new Error('aborted')
  #|     err.name = 'AbortError'
  #|     reject(err)
  #|   }, { once: true })
  #|   try {
  #|     const fs = require('node:fs')
  #|     const size = fs.fstatSync(fd).size
  #|     if (size <= position) { resolve(new Uint8Array(0)); return }
  #|     const want = Math.min(maxLen, size - position)
  #|     const buf = Buffer.alloc(want)
  #|     const n = fs.readSync(fd, buf, 0, want, position)
  #|     resolve(new Uint8Array(buf.buffer, 0, n))
  #|   } catch (e) { reject(new Error(String((e && e.message) || e))) }
  #| })

///|
pub async fn TailReader::read_more(
  self : TailReader,
  max_len~ : Int = 65536,
) -> Bytes raise {
  let chunk = @js_async.run_promise(signal =>
    js_tail_read(self.fd, self.offset.to_double(), max_len, signal))
  raise_pending_error()
  if chunk.length() > 0 {
    self.offset = self.offset + chunk.length().to_int64()
  }
  chunk
}

///|
extern "js" fn js_tail_close(fd : Int) -> Unit =
  #| (fd) => { try { require('node:fs').closeSync(fd) } catch (e) {} }

///|
pub fn TailReader::close(self : TailReader) -> Unit {
  js_tail_close(self.fd)
}

///|
/// 删文件，尽力而为（native 同款语义：后台写端还握着就留着，不报错）。
extern "js" fn js_unlink(path : String) -> Unit =
  #| (path) => { try { require('node:fs').unlinkSync(path) } catch (e) {} }

///|
pub async fn remove_file(path : String) -> Unit {
  js_unlink(path)
}
