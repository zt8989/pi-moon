// 子进程的 js 侧回归（#68）：
//
// MoonBit 的 Array 在 js 后端是 `{ buf, len }` 包装对象，直接跨 FFI 传给
// node 的 `child_process.spawn` 会被当成空参数列表 —— bash 以交互模式启动、
// 等 stdin 永不退出，工具读循环无限等（#68 的挂死本体）。修法是 args 跨
// FFI 走 JSON 字符串（`args_json`），js 侧 `JSON.parse` 还原成真数组。
// 本文件钉住这条 FFI 口径：参数真的传到了子进程、子进程真的退出、输出
// 真的被读到。只在 js 目标跑（native 的 spawn 走 posix，无此问题）。

///|
async test "js spawn：参数跨 FFI 真的传到子进程（#68 回归）" {
  let result = @async.with_task_group(group => {
    let pipe = read_from_process() catch {
      err => {
        return "pipe failed"
      }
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
}
