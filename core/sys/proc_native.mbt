// 子进程：native 侧是 moonbitlang/async 的 process / shell 薄包装。
//
// `OutputPipe` 把「读端 + 写端」收成一个值：调用方只需要把它交给 `spawn`，
// 子进程的 stdout / stderr 就都落到同一根管道上（与 pi 的 merged 输出同形）。

///|
pub(all) struct OutputPipe {
  reader : @process.ReadFromProcess
  writer : &@process.ProcessOutput
}

///|
pub async fn read_from_process() -> OutputPipe raise SysError {
  let (reader, writer) = @process.read_from_process() catch {
    err => raise SysError(err.to_string())
  }
  { reader, writer }
}

///|
pub async fn OutputPipe::read_some(
  self : OutputPipe,
  max_len? : Int = 8192,
) -> Bytes? raise SysError {
  self.reader.read_some(max_len~) catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub fn OutputPipe::close(self : OutputPipe) -> Unit {
  self.reader.close()
}

///|
/// 子进程的 stdin：`reader` 交给 `spawn`，`writer` 留给宿主写。
/// 与 `OutputPipe` 对称 —— 「一根管道，两端各一半」。
///
/// 必须用 `@process.write_to_process()`（进程专用管道）：generic 的
/// `@pipe` 事件循环管道是非阻塞的，子进程那端继承 O_NONBLOCK，
/// `cat` 一读 stdin 就 EAGAIN（resource temporarily unavailable）。
pub(all) struct InputPipe {
  reader : &@process.ProcessInput
  writer : @process.WriteToProcess
}

///|
pub fn write_to_process() -> InputPipe raise SysError {
  let (reader, writer) = @process.write_to_process() catch {
    err => raise SysError(err.to_string())
  }
  { reader, writer }
}

///|
pub async fn InputPipe::write(self : InputPipe, data : String) -> Unit raise SysError {
  self.writer.write(data) catch {
    err => raise SysError(err.to_string())
  }
}

///|
pub fn InputPipe::close(self : InputPipe) -> Unit {
  self.writer.close()
}

///|
pub(all) struct Process {
  inner : @process.Process
}

///|
pub fn Process::cancel(self : Process) -> Unit {
  self.inner.cancel()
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
  let process = @process.spawn(
    group,
    program,
    args,
    extra_env~,
    stdin?=stdin.map(fn(pipe) { pipe.reader }),
    stdout?=pipe.map(fn(pipe) { pipe.writer }),
    stderr?=pipe.map(fn(pipe) { pipe.writer }),
    cwd~,
  ) catch {
    err => raise SysError(err.to_string())
  }
  { inner: process }
}

///|
pub async fn Process::wait(self : Process) -> Int {
  self.inner.wait()
}

///|
/// 常驻子进程（扩展宿主）：一根 stdin、一根输出，生命周期与调用方相同。
///
/// 为什么不用 `spawn`：那个版本要把子进程挂进 `TaskGroup`，任务组一结束进程
/// 就被收掉 —— 而宿主必须活过整个会话。所以这里用 `spawn_orphan`，收尾靠
/// **关 stdin**：宿主的读循环读到 EOF 就自己退出。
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
  let output = read_from_process() catch {
    err => raise SysError(err.to_string())
  }
  let stdin = write_to_process() catch {
    err => raise SysError(err.to_string())
  }
  // stdout / stderr 并到一根管道：宿主把诊断也写成协议里的 log 行（见
  // `host/ext_host.mjs`），这里只当兜底。
  let _ = @process.spawn_orphan(
    program,
    args,
    stdin=stdin.reader,
    stdout=output.writer,
    stderr=output.writer,
    extra_env~,
    cwd~,
    no_console_window=true,
  ) catch {
    err => raise SysError(err.to_string())
  }
  { stdin, output }
}

///|
/// 收尾：关 stdin，宿主读到 EOF 后自己退出。
pub fn Session::close(self : Session) -> Unit {
  self.stdin.close()
}

///|
pub async fn Session::write(self : Session, text : String) -> Unit raise SysError {
  self.stdin.write(text)
}

///|
///|
/// 读一块输出。错误类型与 js 侧对齐（泛型 `raise`，不是 `SysError`）：那边要
/// 把取消错误原样传出去，所以两边签名一致才不需要 `if target`。
pub async fn Session::read_some(
  self : Session,
  max_len? : Int = 8192,
) -> Bytes? raise {
  self.output.read_some(max_len~)
}

///|
async fn capture_once(
  program : String,
  args : Array[String],
  cwd : String,
) -> Capture raise SysError {
  let (code, out, err) = @process.collect_output(program, args, cwd~) catch {
    error => raise SysError(error.to_string())
  }
  {
    code,
    out: @utf8.decode_lossy(out.binary()),
    err: @utf8.decode_lossy(err.binary()),
  }
}

///|
/// 一次性命令：stdout / stderr 合并后一起交回（与 shell 的 `output()` 同形）。
///
/// 这里不用 `@shell.Cmd` —— shell 包只支持 native + wasm，js 端根本没有它；
/// 用 `@process.collect_output_merged` 的话，平台层的 import 表在两端都成立。
pub async fn run_capture(
  program : String,
  args : Array[String],
  cwd? : String = ".",
  timeout_ms? : Int,
) -> Capture raise SysError {
  match timeout_ms {
    Some(ms) =>
      @async.with_timeout(ms, async fn() { capture_once(program, args, cwd) }) catch {
        _ => { code: -1, out: "", err: "timeout" }
      }
    None => capture_once(program, args, cwd)
  }
}
