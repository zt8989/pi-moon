// 子进程的 js 侧回归（#68）：
//
// MoonBit 的 Array 在 js 后端是 `{ buf, len }` 包装对象，直接跨 FFI 传给
// node 的 `child_process.spawn` 会被当成空参数列表 —— bash 以交互模式启动、
// 等 stdin 永不退出，工具读循环无限等（#68 的挂死本体）。修法是 args 跨
// FFI 走 JSON 字符串（`args_json`），js 侧 `JSON.parse` 还原成真数组；
// 结果（`js_capture` 的 [code, out, err] 三元组）同理走 JSON 字符串回来
// （评审 d1d3232 M-A：裸数组 resolve 回 MoonBit 会直接 panic）。
// 本文件钉住这条 FFI 口径：参数真的传到了子进程、子进程真的退出、输出
// 真的被读到、一次性捕获真的能拿全三元组。只在 js 目标跑（native 的
// spawn 走 posix，无此问题）。
//
// 两个用例都套外层 `with_timeout(8000)`：若 FFI 口径回归，子进程会以
// 交互模式等 stdin 挂死 —— 超时让测试必然红而不是把测试进程挂死。

///|
async test "js spawn：参数跨 FFI 真的传到子进程（#68 回归）" {
  let finished = try {
    @async.with_timeout(8000, async fn() {
      let result = @async.with_task_group(group => {
        let pipe = read_from_process() catch {
          err => abort("pipe failed: " + err.to_string())
        }
        defer pipe.close()
        let process = spawn(
          group,
          "/bin/bash",
          ["-c", "echo pi68-$((40+27))"],
          cwd="/tmp",
          pipe~,
        ) catch {
          err => abort("spawn failed: " + err.to_string())
        }
        let mut collected = ""
        let mut reading = true
        while reading {
          let chunk = pipe.read_some() catch {
            _ => None
          }
          match chunk {
            None => reading = false
            Some(bytes) =>
              collected = collected + @utf8.decode_lossy(bytes)
          }
        }
        let code = process.wait()
        "\{code}|\{collected}"
      })
      // 退出码 0 + 参数里的算术真的被 bash 执行了（说明 "-c" 和命令都传到位）。
      assert_eq(result, "0|pi68-67\n")
    })
    true
  } catch {
    _ => false
  }
  // 8s 未收工 = FFI 口径回归（bash 等 stdin），必然红。
  assert_true(finished)
}

///|
/// `run_capture` 的结果三元组经 `Promise[String]`（JSON）跨 FFI 往返：
/// grep / find / bash 探测 / bun 探测在 js 后端都走这一条（#68 评审 M-A）。
async test "js run_capture：三元组 JSON 往返（#68 回归）" {
  let finished = try {
    @async.with_timeout(8000, async fn() {
      let capture = run_capture(
        "/bin/echo",
        ["a", "b"],
        cwd="/tmp",
      ) catch {
        err => abort("run_capture failed: " + err.to_string())
      }
      assert_eq(capture.code, 0)
      assert_eq(capture.out, "a b\n")
      assert_eq(capture.err, "")
      // 多参数 + 退出码非零也原样传回。
      let failing = run_capture(
        "/bin/sh",
        ["-c", "echo boom >&2; exit 3"],
        cwd="/tmp",
      ) catch {
        err => abort("run_capture(2) failed: " + err.to_string())
      }
      assert_eq(failing.code, 3)
      assert_eq(failing.out, "")
      assert_eq(failing.err, "boom\n")
    })
    true
  } catch {
    _ => false
  }
  assert_true(finished)
}
