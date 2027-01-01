// js 侧 grep / find 工具的回归（#68 评审 M-A）：
//
// grep / find 在 js 后端经 `run_capture("rg", ...)` 跨 FFI；`js_capture`
// 的结果三元组若以裸 JS 数组 resolve 回 MoonBit，`run_capture` 会直接
// panic（进程级崩溃，不可 catch）。本文件钉住「js 后端这两个工具真的
// 可用」。只在 js 目标跑（依赖本机 rg）。

///|
fn js_grep_call(id : String, arguments : String) -> @message.ToolCall {
  { id, name: "grep", arguments }
}

///|
fn js_find_call(id : String, arguments : String) -> @message.ToolCall {
  { id, name: "find", arguments }
}

///|
async test "js grep 工具：run_capture 三元组往返，真的能搜到内容" {
  // 在临时目录里放一个已知内容的文件，再 grep 它。
  let dir = @sys.tmpdir("pi68-grep-") catch {
    err => abort("tmpdir failed: " + err.to_string())
  }
  @sys.write_text(
    dir + "/needle.txt",
    "alpha\npi68-needle-here\nomega\n",
    append=false,
  ) catch {
    err => abort("write failed: " + err.to_string())
  }
  let finished = try {
    @async.with_timeout(15000, async fn() {
      let outcome = execute(
        dir,
        js_grep_call(
          "grep-1",
          "{\"pattern\":\"pi68-needle\",\"path\":\".\"}",
        ),
        enabled=["grep"],
      )
      assert_false(outcome.is_error)
      let text = @message.contents_text(outcome.content)
      assert_true(text.contains("pi68-needle-here"))
    })
    true
  } catch {
    _ => false
  }
  assert_true(finished)
}

///|
async test "js find 工具：glob 列出文件（#68 回归）" {
  let dir = @sys.tmpdir("pi68-find-") catch {
    err => abort("tmpdir failed: " + err.to_string())
  }
  @sys.write_text(dir + "/target-a.txt", "x\n", append=false) catch {
    err => abort("write failed: " + err.to_string())
  }
  @sys.write_text(dir + "/target-b.txt", "y\n", append=false) catch {
    err => abort("write failed: " + err.to_string())
  }
  let finished = try {
    @async.with_timeout(15000, async fn() {
      let outcome = execute(
        dir,
        js_find_call("find-1", "{\"pattern\":\"target-*.txt\",\"path\":\".\"}"),
        enabled=["find"],
      )
      assert_false(outcome.is_error)
      let text = @message.contents_text(outcome.content)
      assert_true(text.contains("target-a.txt"))
      assert_true(text.contains("target-b.txt"))
    })
    true
  } catch {
    _ => false
  }
  assert_true(finished)
}

///|
fn js_bash_call(id : String, arguments : String) -> @message.ToolCall {
  { id, name: "bash", arguments }
}

///|
/// T15：js 端的文件直写路径 —— `stdio: ['ignore', fd, fd]` 与 TailReader
/// 的 readSync 增量读。验证后台不拖住、结果与退出码正确。
async test "js bash：echo / exit code / 后台不拖住（文件直写）" {
  let dir = @sys.tmpdir("pi-moon-js-bash-") catch {
    err => abort("tmpdir failed: " + err.to_string())
  }
  // 普通命令 + 退出码。
  let hi = try {
    @async.with_timeout(15000, async fn() {
      execute(dir, js_bash_call("bash-1", "{\"command\":\"echo hi\"}"))
    })
  } catch {
    _ => abort("echo hi timed out")
  }
  assert_eq(hi.is_error, false)
  assert_eq(@message.contents_text(hi.content).trim().to_owned(), "hi")
  let failed = try {
    @async.with_timeout(15000, async fn() {
      execute(dir, js_bash_call("bash-2", "{\"command\":\"exit 3\"}"))
    })
  } catch {
    _ => abort("exit 3 timed out")
  }
  assert_eq(failed.is_error, true)
  assert_true(
    @message.contents_text(failed.content).contains("exited with code 3"),
  )
  // 后台进程不拖住：sleep 3 & 立即返回。
  let t0 = @async.now()
  let background = try {
    @async.with_timeout(15000, async fn() {
      execute(
        dir,
        js_bash_call("bash-3", "{\"command\":\"sleep 3 & echo started\"}"),
      )
    })
  } catch {
    _ => abort("background call timed out")
  }
  let elapsed = @async.now() - t0
  assert_eq(background.is_error, false)
  assert_true(
    @message.contents_text(background.content).contains("started"),
  )
  assert_true(elapsed < 2500)
}
