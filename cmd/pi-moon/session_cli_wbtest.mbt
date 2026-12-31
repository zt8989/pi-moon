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

///|
test "session_args_check：未知 / 重复 / 位置参数都拒；已知 flag 放行" {
  let allowed = ["--session", "--agent-dir", "--jsonpath"]
  // 全部已知 → None
  assert_eq(
    session_args_check(
      ["session", "get", "--session", "a", "--jsonpath", "$.id"],
      allowed,
    ),
    None,
  )
  // 内联写法同义且不误判重复
  assert_eq(
    session_args_check(["session", "get", "--session=a"], allowed),
    None,
  )
  // 未知 flag（拼错变体也在内）
  assert_true(
    session_args_check(["session", "get", "--jsonpth", "$.id"], allowed)
    is Some(_),
  )
  // 重复 flag
  assert_true(
    session_args_check(["session", "get", "--session", "a", "--session", "b"], allowed)
    is Some(_),
  )
  // 位置参数
  assert_true(session_args_check(["session", "get", "extra"], allowed) is Some(_))
  // patch 的 allowed 不同
  assert_eq(
    session_args_check(["session", "patch", "--json", "{}"], ["--session", "--agent-dir", "--json"]),
    None,
  )
  assert_true(
    session_args_check(["session", "patch", "--jsonpath", "$.id"], ["--session", "--agent-dir", "--json"])
    is Some(_),
  )
}

///|
/// 写一份极小会话文件（header + user + assistant）供 get 过滤测试。
async fn cli_write_session(path : String) -> Unit {
  let user = "{\"op\":\"message\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"问\"}],\"timestamp\":1,\"compaction_summary\":false,\"tokens_before\":0}}"
  let assistant = "{\"op\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_call\",\"id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"}],\"stop_reason\":\"tool_use\",\"error_message\":null,\"usage\":null,\"timestamp\":2}}"
  let text = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"t\",\"cwd\":\".\"}\n" +
    user + "\n" +
    assistant + "\n"
  @fs.write_file(path, text) catch {
    err => abort(err.to_string())
  }
}

///|
async test "session_get_filtered：整份 transcript 求值，输出匹配节点数组" {
  let path = "_build/session-test/cli-get-filter.jsonl"
  @sys.mkdir_p("_build/session-test") catch {
    _ => ()
  }
  @fs.remove(path) catch {
    _ => ()
  }
  cli_write_session(path)
  let file = match @session.read_transcript(path) {
    Some(file) => file
    None => abort("transcript missing")
  }
  // 规划 §6.2 示例：entries[-2:] → 两条整 entry（根是 {session,file,model,entries}）
  match session_get_filtered(file, "entries[-2:]") {
    Ok(values) => {
      assert_true(values is Array(_))
      match values {
        Array(items) => {
          assert_eq(items.length(), 2)
          assert_true(items[0].stringify().contains("\"ref\":"))
        }
        _ => abort("应是数组")
      }
    }
    Err(err) => abort(err.message)
  }
  // 规划 §6.2 示例：entries[?(@.deleted==false)] → 全部条目（deleted 恒 false）
  match session_get_filtered(file, "entries[?(@.deleted==false)]") {
    Ok(values) =>
      match values {
        Array(items) => assert_eq(items.length(), 2)
        _ => abort("应是数组")
      }
    Err(err) => abort(err.message)
  }
  // 规划 §6.2 示例：定位到行后取消息内容 → 单节点数组
  match session_get_filtered(file, "entries[?(@.ref.line==2)].message.content[0].text") {
    Ok(values) => assert_eq(values.stringify(), "[\"问\"]")
    Err(err) => abort(err.message)
  }
  // 规划 §6.2 示例：过滤后取 ref.line → [2,3]
  match session_get_filtered(file, "entries[?(@.message.role)].ref.line") {
    Ok(values) => assert_eq(values.stringify(), "[2,3]")
    Err(err) => abort(err.message)
  }
  // ! 非 = 存在取反（review 张力① 口径）：message 键在每条 entry 上恒存在
  // → 无命中；「未删条目」请用比较式 @.deleted==false（上面已验）。
  match session_get_filtered(file, "entries[?(!@.message)]") {
    Ok(values) =>
      match values {
        Array(items) => assert_eq(items.length(), 0)
        _ => abort("应是数组")
      }
    Err(err) => abort(err.message)
  }
  match session_get_filtered(file, "entries[?(!@.nonexistent)]") {
    Ok(values) =>
      match values {
        Array(items) => assert_eq(items.length(), 2)
        _ => abort("应是数组")
      }
    Err(err) => abort(err.message)
  }
  // 无命中：空数组（不是错误）
  match session_get_filtered(file, "$.nope") {
    Ok(values) => assert_eq(values.stringify(), "[]")
    Err(err) => abort(err.message)
  }
  // 查询串不合法：Err 带位置（at 是第二个 . 的下标）
  match session_get_filtered(file, "$.a..b") {
    Ok(_) => abort("应报错")
    Err(err) => assert_eq(err.at, 4)
  }
  @fs.remove(path) catch {
    _ => ()
  }
}
