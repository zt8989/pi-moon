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

// ─── 末行两行制格式（#77，格式由这里钉死） ───

///|
fn split_lines(text : String) -> Array[String] {
  let lines : Array[String] = []
  for line in text.split("\n") {
    lines.push(line.to_owned())
  }
  lines
}

///|
/// 一问一答跑完的 state（步=1、stop_cause=Completed），usage 可再覆盖。
fn report_state_with_turn(
  usage : @message.Usage?,
) -> @state.AgentState {
  let (state, _) = @loop.reduce(
    @state.create_initial_state({
      system_prompt: "你是助手",
      provider_name: "p",
      model_id: "m",
      thinking_level: "off",
      tool_names: [],
      max_turns: None,
      max_llm_attempts: 2,
      llm_timeout_ms: 120000L,
      session_id: "s-report",
      cwd: ".",
      session_path: "",
      trace: None,
    }),
    @action.UserMessage({ text: "问", content: [], }),
    1L,
  )
  let (state, _) = @loop.reduce(state, @action.TurnStart, 2L)
  let (state, _) = @loop.reduce(state, @action.StepStart, 3L)
  let (state, _) = @loop.reduce(state, @action.AgentRun(None), 4L)
  let (state, _) = @loop.reduce(
    state,
    @action.LlmDone({
      message: {
        content: [@message.Text("答")],
        stop_reason: "stop",
        error_message: None,
        usage,
        timestamp: 5L,
      },
      node_id: None,
    }),
    6L,
  )
  let (state, _) = @loop.reduce(state, @action.TurnEnd, 7L)
  state
}

///|
fn usage_of_values(
  input : Int32,
  cache_read : Int32,
  cache_creation : Int32,
  output : Int32,
  reasoning : Int32,
  cost : Double,
) -> @message.Usage {
  {
    input_tokens: input,
    cache_read_tokens: cache_read,
    cache_creation_tokens: cache_creation,
    output_tokens: output,
    reasoning_tokens: reasoning,
    total_tokens: input + cache_read + cache_creation + output,
    cost_total: cost,
  }
}

///|
/// T-C1：无缓存、无恢复、有 cost —— 行 1 与旧格式逐字节同形，无行 2（单次调用无末步明细）。
test "format_report：无缓存时行 1 与旧格式同形（T-C1）" {
  let state = report_state_with_turn(
    Some(usage_of_values(90, 0, 0, 67, 0, 0.0)),
  )
  let text = format_report(state, @message.zero_usage)
  let lines = split_lines(text)
  assert_eq(lines.length(), 2)
  // 行 1：`[p/m] <stop>  步=1  tokens: 90 in / 67 out`（cost 0 不显示）。
  assert_eq(
    lines[0],
    "[p/m] 模型说完了  步=1  tokens: 90 in / 67 out",
  )
  // 行 2：本次 = 末步 = 这一条。
  assert_eq(
    lines[1],
    "  本次 90 in / 67 out · 末步 90 in / 67 out",
  )
}

///|
/// T-C2：有缓存 —— 行 1 带 (+N cache)、行 2 带思考与末步明细（计划 §1.5）。
test "format_report：缓存与思考的两行制（T-C2）" {
  let state = report_state_with_turn(None)
  // 直接盖累计：两步调用的合成（§1.5 数字：7451 in / 7296 cache / 156 out，
  // 思考 132；末步 104 in / 7296 cache / 23 out）。
  let state = {
    ..state,
    session_usage: usage_of_values(7451, 7296, 0, 156, 132, 0.0014145),
    usage: Some(usage_of_values(104, 7296, 0, 23, 20, 0.00024598)),
  }
  let text = format_report(state, @message.zero_usage)
  let lines = split_lines(text)
  assert_eq(lines.length(), 2)
  assert_eq(
    lines[0],
    "[p/m] 模型说完了  步=1  tokens: 7451 in (+7296 cache) / 156 out  cost: 0.0014145",
  )
  assert_true(lines[1].contains("本次 7451 in (+7296 cache) / 156 out（思考 132） · 末步 104 in (+7296 cache) / 23 out"))
}

///|
/// T-C3：cost 浮点尾数只在展示时四舍五入到 1e-7。
test "format_report：cost 尾数四舍五入（T-C3）" {
  let state = report_state_with_turn(None)
  let state = {
    ..state,
    session_usage: usage_of_values(100, 0, 0, 50, 0, 0.0022682999999999996),
    usage: Some(usage_of_values(100, 0, 0, 50, 0, 0.0022682999999999996)),
  }
  let text = format_report(state, @message.zero_usage)
  assert_true(text.contains("cost: 0.0022683"))
  assert_false(text.contains("0.00226829999"))
}

///|
/// T-C4：基线 ≠ 0（模拟 -c 恢复）—— 行 1 仍是会话累计，本次 = 会话 − 基线。
test "format_report：基线扣除的「本次」（T-C4）" {
  let state = report_state_with_turn(None)
  let state = {
    ..state,
    session_usage: usage_of_values(1010, 200, 0, 105, 0, 0.31),
    usage: Some(usage_of_values(10, 200, 0, 5, 0, 0.01)),
  }
  let baseline = usage_of_values(1000, 200, 0, 100, 0, 0.3)
  let text = format_report(state, baseline)
  let lines = split_lines(text)
  // 行 1 = 会话累计（1010）。
  assert_eq(
    lines[0],
    "[p/m] 模型说完了  步=1  tokens: 1010 in (+200 cache) / 105 out  cost: 0.31",
  )
  // 行 2：本次 = 10 in / 5 out（cache 已被基线扣完）；末步仍带缓存。
  assert_true(lines[1].contains("本次 10 in / 5 out · 末步 10 in (+200 cache) / 5 out"))
}

///|
/// T-C5：零调用（模型一次没答、无恢复历史）→ 只打 tokens: -，无行 2（无内容可明细）。
test "format_report：零调用（T-C5）" {
  let state = report_state_with_turn(None)
  let text = format_report(state, @message.zero_usage)
  assert_true(text.contains("tokens: -"))
  assert_false(text.contains("本次"))
  assert_false(text.contains("cost:"))
}

///|
/// T26（内核侧）：provider_hooks 的 unattended 谓词 —— 默认恒假（既有调用
/// 方零侵入），显式传入的谓词原样生效。Web 工厂闭包读条目 Ref 的接线在
/// 4b（webpage_unattended_wbtest）里验。
test "provider_hooks：unattended 默认恒假，传入的谓词生效" {
  let abort : @ref.Ref[Bool] = @ref.Ref(false)
  let default_hooks = provider_hooks(abort, false, false, false)
  assert_eq((default_hooks.unattended)(), false)
  let unattended_hooks = provider_hooks(
    abort,
    false,
    false,
    false,
    unattended=fn() { true },
  )
  assert_eq((unattended_hooks.unattended)(), true)
  assert_eq((unattended_hooks.unattended)(), true)
}
