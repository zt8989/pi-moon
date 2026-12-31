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

// ─── drop_unexecutable（恢复会话里的扩展工具声明过滤） ──────────────

///|
/// 死双工：不出不被调用，只为构造出类型完整的会话。
fn dead_duplex() -> @rpc.Duplex {
  {
    read: async fn(_max) { Ok(None) },
    write: async fn(_text) { Ok(()) },
    close: fn() { () },
  }
}

///|
fn ext_session_owning(names : Array[String]) -> @ext.ExtSession {
  {
    name: "t",
    tools: names,
    tool_definitions: [],
    commands: [],
    events: [],
    unsupported: [],
    denied: [],
    built: true,
    ms: 0,
    rpc: @rpc.Session::new(dead_duplex()),
  }
}

///|
fn tool_def(name : String) -> @action.PromptToolDefinition {
  { name, description: "", parameters: "{}" }
}

///|
test "drop_unexecutable：空名册 / 无远程时，内置之外全剔除" {
  let (kept, dropped) = drop_unexecutable(
    [tool_def("bash"), tool_def("fusion_reason")],
    @ext.ExtRuntime::new(),
    None,
  )
  assert_eq(kept.map(fn(d) { d.name }), ["bash"])
  assert_eq(dropped, ["fusion_reason"])
}

///|
test "drop_unexecutable：扩展名册认领的名字保留" {
  let runtime = @ext.ExtRuntime::new()
  runtime.push(ext_session_owning(["fusion_reason"]))
  let (kept, dropped) = drop_unexecutable(
    [tool_def("bash"), tool_def("fusion_reason")],
    runtime,
    None,
  )
  assert_eq(kept.map(fn(d) { d.name }), ["bash", "fusion_reason"])
  assert_eq(dropped, [])
  runtime.close()
}

///|
test "drop_unexecutable：远程名册认领的名字保留" {
  let remote : @rtools.RemoteTools = {
    address: "127.0.0.1:1",
    rpc: @rpc.Session::new(dead_duplex()),
    definitions: [tool_def("remote_tool")],
  }
  let (kept, dropped) = drop_unexecutable(
    [tool_def("bash"), tool_def("fusion_reason"), tool_def("remote_tool")],
    @ext.ExtRuntime::new(),
    Some(remote),
  )
  assert_eq(kept.map(fn(d) { d.name }), ["bash", "remote_tool"])
  assert_eq(dropped, ["fusion_reason"])
}

///|
/// B1：`--idle-timeout` / `--max-call-time` 单位为秒（可小数），内部仍是
/// 毫秒。小数不能被截断成整数秒（`1.5s` ≠ `1s`）。
test "parse_args：--idle-timeout/--max-call-time 单位为秒（可小数）" {
  assert_eq(parse_args(["--idle-timeout", "0.5"]).idle_timeout_ms, 500)
  assert_eq(parse_args(["--idle-timeout=1.5"]).idle_timeout_ms, 1500)
  assert_eq(parse_args(["--idle-timeout", "120"]).idle_timeout_ms, 120000)
  assert_eq(parse_args(["--max-call-time", "2.5"]).max_call_time_ms, 2500)
  assert_eq(parse_args(["--max-call-time=0"]).max_call_time_ms, 0)
  // 默认值：idle 120s，max-call-time 关。
  let defaults = parse_args([])
  assert_eq(defaults.idle_timeout_ms, 120000)
  assert_eq(defaults.max_call_time_ms, 0)
}

///|
/// B1/m3：非法秒数给 `CliError`（不再静默截断：`0` 秒等于关掉 idle；
/// 负数没有意义；`0.0001` 秒取整后 0ms 同样拒）。
test "parse_args：非法秒数抛 BadTimeout" {
  assert_true(
    arg_error_or_empty(["--idle-timeout", "0"]).contains("必须是正数秒"),
  )
  assert_true(
    arg_error_or_empty(["--idle-timeout", "-1"]).contains("必须是正数秒"),
  )
  assert_true(
    arg_error_or_empty(["--idle-timeout", "0.0001"]).contains("必须是正数秒"),
  )
  assert_true(
    arg_error_or_empty(["--max-call-time", "-1"]).contains("必须是正数秒"),
  )
  assert_true(arg_error_or_empty(["--idle-timeout", "abc"]).contains("not a number"))
}
