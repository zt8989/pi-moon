// js 侧 readdir 的 FFI 回归（#68 评审 m-C）：
//
// `js_readdir` 返回裸 JS 数组会让 MoonBit 侧读到 undefined（MoonBit 的
// Array 在 js 后端是 `{ buf, len }` 包装）；修后返回包装对象。本文件钉住
// 「js 后端 readdir 真的可用」：非空、隐藏过滤口径正确。只在 js 目标跑。

///|
async test "js readdir：非空且隐藏过滤口径正确（#68 回归）" {
  let finished = try {
    @async.with_timeout(8000, async fn() {
      let visible = readdir("/tmp", include_hidden=false) catch {
        err => abort("readdir failed: " + err.to_string())
      }
      let with_hidden = readdir("/tmp", include_hidden=true) catch {
        err => abort("readdir(hidden) failed: " + err.to_string())
      }
      // /tmp 在常规环境下必有若干条目；无隐藏项时两者相等。
      assert_true(visible.length() > 0)
      assert_true(with_hidden.length() >= visible.length())
      for name in visible {
        assert_false(name.has_prefix("."))
      }
    })
    true
  } catch {
    _ => false
  }
  assert_true(finished)
}
