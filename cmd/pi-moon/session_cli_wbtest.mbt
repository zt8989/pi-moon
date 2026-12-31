// session get / patch 的 --session 目标解析（功能③）。
//
// 覆盖顺序：显式 --session > PI_MOON_SESSION（非空）> MissingValue。
// env 是注入的 Map，不改进程环境就能覆盖三分支（与 session_agent_dir 的
// 注入风格一致）。

///|
/// session_target 的非 raising 视图：报错归一成空串（合法目标永不为空串
/// —— 显式 `--session ""` 会按实现落回 env 再报错），方便断言分支。
async fn target_or_blank(
  argv : Array[String],
  env : Map[String, String],
) -> String {
  session_target(argv, env) catch {
    _ => ""
  }
}

///|
async test "session_target：显式 --session 压过环境变量；无 flag 回落 PI_MOON_SESSION" {
  let env : Map[String, String] = Map([
    ("PI_MOON_SESSION", "/tmp/from-env.jsonl"),
  ])
  // 显式 flag 胜。
  assert_eq(
    target_or_blank(["session", "get", "--session", "/tmp/explicit.jsonl"], env),
    "/tmp/explicit.jsonl",
  )
  // --session= 内联写法同义。
  assert_eq(
    target_or_blank(["session", "get", "--session=/tmp/inline.jsonl"], env),
    "/tmp/inline.jsonl",
  )
  // 无 flag：回落环境变量。
  assert_eq(target_or_blank(["session", "get"], env), "/tmp/from-env.jsonl")
}

///|
async test "session_target：无 flag 无 env 报错；空串 env 视为未设" {
  let empty : Map[String, String] = Map([])
  assert_eq(target_or_blank(["session", "get"], empty), "")
  // 空串 env 视为未设（--no-session 会话不注入；手工 export 空串同理）。
  let blank : Map[String, String] = Map([("PI_MOON_SESSION", "")])
  assert_eq(target_or_blank(["session", "get"], blank), "")
  // 显式 flag 但没给值：同样报错（env 不兜底）。
  assert_eq(target_or_blank(["session", "patch", "--session"], blank), "")
}

///|
async test "session_target：get 与 patch 共用一个解析函数（patch 同形三分支）" {
  let env : Map[String, String] = Map([
    ("PI_MOON_SESSION", "/tmp/from-env.jsonl"),
  ])
  assert_eq(
    target_or_blank(["session", "patch", "--json", "{}"], env),
    "/tmp/from-env.jsonl",
  )
  assert_eq(
    target_or_blank(
      ["session", "patch", "--session", "/tmp/x.jsonl", "--json", "{}"],
      env,
    ),
    "/tmp/x.jsonl",
  )
  let empty : Map[String, String] = Map([])
  assert_eq(target_or_blank(["session", "patch", "--json", "{}"], empty), "")
}
