// parse_args 的 `--ext` 臂：三种取值、后者覆盖、缺值 / 坏值 / 未知旗标。
// 纯解析，不摸文件系统：js 与 native 都跑。

///|
/// 抛错就返回文案，成功返回空串（`cli_error_text` 与实际打出去的一致）。
fn arg_error_or_empty(argv : Array[String]) -> String {
  try {
    let _ = parse_args(argv)
    ""
  } catch {
    err => cli_error_text(err)
  }
}

///|
test "parse_args：--ext 三种取值" {
  let all = parse_args(["--ext", "all"])
  assert_eq(all.ext, @ext.ExtSelection::All)
  let named = parse_args(["--ext=a,b"])
  assert_eq(named.ext, @ext.ExtSelection::Named(["a", "b"]))
  let none = parse_args(["--ext", "none"])
  assert_eq(none.ext, @ext.ExtSelection::None)
}

///|
test "parse_args：重复 --ext 后者覆盖（与其它带值旗标一致）" {
  let args = parse_args(["--ext", "none", "--ext", "x"])
  assert_eq(args.ext, @ext.ExtSelection::Named(["x"]))
}

///|
test "parse_args：--ext 缺值 / 坏值 / 相邻未知旗标" {
  // 缺值。
  assert_eq(arg_error_or_empty(["--ext"]), "missing value for --ext")
  // 只有逗号 = 空名单 = BadExt（与「缺值」是两种错误）。
  assert_eq(
    arg_error_or_empty(["--ext", ","]),
    "--ext 的值不对：,（写 all、none 或逗号分隔的扩展名）",
  )
  // pi 的 -e/--extension <path> 不是本开关：依旧未知旗标。
  assert_eq(
    arg_error_or_empty(["--extension", "x"]),
    "unknown flag: --extension",
  )
}

///|
test "parse_args：不带 --ext 时默认 None（不装载）" {
  let args = parse_args([])
  assert_eq(args.ext, @ext.ExtSelection::None)
}
