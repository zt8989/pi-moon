// fs 的 native-only 验证（真实文件 IO）。

///|
async test "m-4：mtime 是 Unix 毫秒 —— 刚写的文件 ≥ 2026-01-01（修前是 1970 的秒数）" {
  // R4 m-4：@fs.mtime 返回 (秒, 纳秒)，以前直接把秒当毫秒返回，侧栏所有会话
  // time 都是 1970（1798636348 秒 → "1970-01-21T19-37-16-348Z"）。
  mkdir_p("_build/sys-test") catch { _ => abort("mkdir") }
  let path = "_build/sys-test/mtime-probe.txt"
  write_text(path, "x") catch { _ => abort("write") }
  let ms = mtime(path) catch { err => abort(err.to_string()) }
  // 2026-01-01T00:00:00Z = 1767225600000 ms。
  if ms < 1767225600000L {
    abort("mtime 像是秒数而不是毫秒：\{ms}")
  }
  // 与 now() 同口径（相差不到 1 小时，CI 时钟漂移也够）。
  let now = now()
  let delta = now - ms
  if !(delta < 3600000L && delta > -3600000L) {
    abort("mtime=\{ms} now=\{now} 不同口径")
  }
  @fs.remove(path) catch { _ => () }
}
