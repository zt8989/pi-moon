// 工具表与工具执行 —— 离线测试，不碰网络。
//
// 开关规则（`defaultTools`）与 pi 逐条对齐；执行部分用 `_build/` 下的临时目录，
// 跑完就删。

///|
test "默认开启集合：Windows 是 bash+powershell，其它平台只有 bash" {
  assert_eq(resolve_tool_selection(None, false).join(","), "bash")
  assert_eq(resolve_tool_selection(None, true).join(","), "bash,powershell")
  // 空数组也走默认。
  assert_eq(resolve_tool_selection(Some([]), false).join(","), "bash")
  assert_eq(resolve_tool_selection(Some([]), true).join(","), "bash,powershell")
}

///|
test "defaultTools：带前缀的增删、不带前缀的替换（M-B：非暴露面名字被滤掉）" {
  // 只有 +/− → 在平台默认集合上打补丁；非暴露面的名字（grep 不在 bash/powershell 里）被忽略。
  assert_eq(
    resolve_tool_selection(Some(["+grep"]), false).join(","),
    "bash",
  )
  assert_eq(
    resolve_tool_selection(Some(["-powershell"]), true).join(","),
    "bash",
  )
  // pi 老用户的 settings.json 写着 read/write/edit/bash：过滤后只剩 bash，
  // 不会把 bash-only 工具面静默打回四个工具（M-B 主场景）。
  assert_eq(
    resolve_tool_selection(Some(["read", "bash", "edit", "write"]), false)
    .join(","),
    "bash",
  )
  // 出现 plain 但全被滤掉 → 回平台默认。
  assert_eq(
    resolve_tool_selection(Some(["read", "ls", "+grep", "-ls"]), false).join(","),
    "bash",
  )
  // 重复的 + 不产生重复项。
  assert_eq(
    resolve_tool_selection(Some(["bash", "+powershell", "+powershell"]), true)
    .join(","),
    "bash,powershell",
  )
  // 未知名字不报错也不剔除；显式点名非暴露面工具走 CLI -t 逃生口（不经本函数）。
  let names = resolve_tool_selection(Some(["read", "not-a-tool"]), false)
  assert_eq(names.join(","), "bash")
}

///|
test "exclude_tools 从选择里去掉名字" {
  assert_eq(
    exclude_tools(["read", "bash", "grep"], ["bash"]).join(","),
    "read,grep",
  )
}

///|
test "内置名单与工具面：两个名单各司其职，schema 是合法 JSON" {
  // 实现名单（8 个，与 pi / 远程宿主注册表同源）。
  assert_eq(
    builtin_tool_names.join(","),
    "read,write,edit,bash,powershell,grep,find,ls",
  )
  // 工具面（暴露给模型的）只有 shell。
  assert_eq(exposed_tool_names.join(","), "bash,powershell")
  for name in builtin_tool_names {
    let definition = match builtin_tool_definition(name) {
      Some(definition) => definition
      None => abort("missing definition: " + name)
    }
    assert_eq(definition.name, name)
    let schema = @json.parse(definition.parameters) catch {
      _ => abort("invalid schema JSON: " + name)
    }
    match schema {
      Object(_) => ()
      _ => abort("schema is not an object: " + name)
    }
  }
}

///|
test "glob 匹配器：* / ** / 字符集合" {
  assert_true(glob_match("*.mbt", "core/tools/exec.mbt"))
  assert_true(glob_match("src/**/*.spec.ts", "src/a/b/x.spec.ts"))
  assert_true(glob_match("**/*.json", "moon.mod.json"))
  assert_false(glob_match("*.mbt", "core/tools/exec.mbt.bak"))
  assert_true(glob_match("[a-c]*.txt", "beta.txt"))
  assert_false(glob_match("[a-c]*.txt", "delta.txt"))
}

///|
test "截断：头部按行 / 按字节，尾部保留最后几行" {
  let text = "1\n2\n3\n4\n5"
  let head = truncate_head(text, max_lines=2, max_bytes=1024)
  assert_eq(head.truncated, true)
  assert_eq(head.content, "1\n2")
  assert_eq(head.truncated_by, "lines")
  let tail = truncate_tail(text, max_lines=2, max_bytes=1024)
  assert_eq(tail.content, "4\n5")
  let bytes = truncate_head("abcdefghij", max_lines=100, max_bytes=4)
  assert_eq(bytes.truncated, true)
  assert_eq(bytes.truncated_by, "bytes")
}

///|
test "T6：truncate_middle 按行 1/3:2/3，标记含行区间与检索命令" {
  let lines : Array[String] = []
  for i in 1..<31 {
    lines.push(if i < 10 { "L0" + i.to_string() } else { "L" + i.to_string() })
  }
  let text = lines.join("\n")
  let result = truncate_middle(text, max_lines=9, full_output_path="/tmp/full.log")
  assert_eq(result.truncated, true)
  assert_eq(result.in_line_cut, false)
  assert_true(result.content.has_prefix("L01\nL02\nL03\n"))
  assert_true(result.content.has_suffix("L25\nL26\nL27\nL28\nL29\nL30"))
  let marker = result.marker
  assert_true(marker.contains("21 lines omitted"))
  assert_true(marker.contains("lines 4-24 of 30"))
  assert_true(marker.contains("sed -n '4,24p' /tmp/full.log"))
  assert_true(marker.contains("grep -n '<pattern>' /tmp/full.log"))
  assert_true(marker.contains("full output"))
  assert_eq(marker, find_truncation_marker(result.content).unwrap_or(""))
}

///|
///|
/// 字符串重复（测试用；core 没有 String::repeat）。
fn repeat_str(text : String, times : Int) -> String {
  let builder = StringBuilder()
  for _ in 0..<times {
    builder.write_string(text)
  }
  builder.to_string()
}

///|
test "T7：单行超长行内切与 UTF-8 边界" {
  let long_line = repeat_str("A", 150) + repeat_str("B", 150)
  let result = truncate_middle(long_line, max_bytes=90)
  assert_eq(result.truncated, true)
  assert_eq(result.in_line_cut, true)
  assert_true(result.content.has_prefix(repeat_str("A", 30) + "\n"))
  assert_true(result.content.has_suffix("\n" + repeat_str("B", 60)))
  assert_true(result.marker.contains("210 bytes omitted inside line 1 of 1"))
  // é 是两字节：头 20 字节 = 10 个，尾 40 字节 = 20 个，都不劈字符。
  let accented = repeat_str("é", 100)
  let cut = truncate_middle(accented, max_bytes=60)
  assert_eq(cut.in_line_cut, true)
  assert_true(cut.content.has_prefix(repeat_str("é", 10) + "\n"))
  assert_true(cut.content.has_suffix("\n" + repeat_str("é", 20)))
}

///|
test "F1：末行单独超长不少尾（对 truncate_tail 无回归）" {
  // 两行、末行 300 字节：尾预算 60 字节 → 尾保留末行后缀，缩尾逻辑不得把它冲掉
  // （修复前：tail 被重算成整行 → 空，末行尾 60B 整段丢失）。
  let text = "a\n" + repeat_str("B", 300)
  let result = truncate_middle(text, max_bytes=90, full_output_path="/tmp/f1.log")
  assert_eq(result.truncated, true)
  assert_eq(result.last_line_partial, true)
  assert_eq(result.in_line_cut, false)
  // 尾在：末行后缀 60 个 B 原样保留。
  assert_true(result.content.has_suffix("\n" + repeat_str("B", 60)))
  // 头是第一行整行。
  assert_true(result.content.has_prefix("a\n"))
  // 标记说实话：省的是末行的开头，并给出 sed / grep 入口。
  assert_true(result.marker.contains("241 bytes omitted inside line 2 of 2"))
  assert_true(result.marker.contains("grep -n '<pattern>' /tmp/f1.log"))
  assert_true(result.marker.contains("sed -n '2p' /tmp/f1.log"))
  assert_true(find_truncation_marker(result.content).unwrap_or("") == result.marker)
}

///|
test "F1：首行超长 + 多行 —— 标记含整行省略区间与 sed/grep" {
  // 首行 20KB（> 头预算 17066）+ 3000 条小行：省的不只是首行尾部，
  // 还有整行 2..1666 —— 修复前标记只说 inside line 1，漏报整行区间。
  let lines : Array[String] = [repeat_str("A", 20000)]
  for i in 1..<3001 {
    lines.push(if i < 10 { "L000" + i.to_string() } else if i < 100 { "L00" + i.to_string() } else if i < 1000 { "L0" + i.to_string() } else { "L" + i.to_string() })
  }
  let result = truncate_middle(lines.join("\n"), full_output_path="/tmp/f1b.log")
  assert_eq(result.truncated, true)
  assert_eq(result.in_line_cut, true)
  assert_eq(result.last_line_partial, false)
  // 头 = 首行前缀（UTF-8 安全的 17066 个 A），尾 = L1667..L3000。
  assert_true(result.content.has_prefix(repeat_str("A", 17066) + "\n"))
  assert_true(result.content.has_suffix("\nL3000"))
  // 标记：行内切 + 整行省略区间 + 现成检索命令。（A 行占第 1 行，整行省略
  // 是行号 2..1667；尾保留的是行号 1668..3001。）
  assert_true(result.marker.contains("bytes omitted inside line 1"))
  assert_true(result.marker.contains("lines 2-1667 of 3001 omitted"))
  assert_true(result.marker.contains("grep -n '<pattern>' /tmp/f1b.log"))
  assert_true(result.marker.contains("sed -n '2,1667p' /tmp/f1b.log"))
  assert_eq(result.omitted_first_line, 2)
  assert_eq(result.omitted_last_line, 1667)
  // 区间行抽查：行号 1668（尾首行）的字符串标签是 L1667（标签比行号小 1，
  // 因为 A 行占了第 1 行）。
  assert_true(lines[1667] == "L1667")
}

///|
test "T8：不超限原样返回，无标记" {
  let text = "a\nb\nc"
  let result = truncate_middle(text)
  assert_eq(result.truncated, false)
  assert_eq(result.content, text)
  assert_eq(result.marker, "")
  assert_true(find_truncation_marker(text) is None)
}

///|
async test "T9：标记行号与 sed 口径一致" {
  let cwd = "_build/tools-t9"
  remove_dir(cwd)
  @fs.mkdir(cwd, recursive=true)
  let lines : Array[String] = []
  for i in 1..<31 {
    lines.push("line-" + i.to_string())
  }
  let script = "printf '%s\\n' " + lines.join(" ") + " > rows.txt"
  let ran = execute(cwd, { id: "1", name: "bash", arguments: "{\"command\":\"" + script + "\"}" })
  assert_eq(ran.is_error, false)
  // sed 取的行区间与标记声明的一致（标记说省了 4-24，sed 就能原样取出 4-24）。
  let sed = execute(cwd, {
    id: "2",
    name: "bash",
    arguments: "{\"command\":\"sed -n '4,24p' rows.txt\"}",
  })
  let expected : Array[String] = []
  for i in 4..<25 {
    expected.push("line-" + i.to_string())
  }
  assert_eq(
    @message.contents_text(sed.content),
    expected.join("\n") + "\n",
  )
  remove_dir(cwd)
}

///|
/// 纯 bash 内建的大输出生成器：3000 行。不用一条超长 printf —— Windows 的
/// CreateProcess 命令行有 32KB 上限，长命令在两端都不可靠。
fn long_output_command(prefix : String, count : Int) -> String {
  "i=1; while [ $i -le " +
  count.to_string() +
  " ]; do echo " +
  prefix +
  "$i; i=$((i+1)); done"
}

///|
async test "T10：bash 长输出头尾都在，标记路径的文件真实存在" {
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"" + long_output_command("line-", 3000) + "\"}",
  })
  assert_eq(outcome.is_error, false)
  let text = @message.contents_text(outcome.content)
  assert_true(text.contains("line-1\n"))
  assert_true(text.has_suffix("line-3000"))
  let marker = find_truncation_marker(text)
  assert_true(marker is Some(_))
  let path = match marker {
    Some(marker) => {
      // 标记里 "full output ...: <path>" 段，取到下一个 ";" 为止。
      let at = match marker.find("full output") {
        Some(at) => at
        None => abort("marker has no full output section")
      }
      let rest = marker[at + "full output".length():].to_owned()
      let colon = match rest.find(": ") {
        Some(colon) => colon
        None => abort("marker has no path")
      }
      let tail = rest[colon + 2:].to_owned()
      match tail.find(";") {
        Some(semi) => tail[:semi].to_owned()
        None => tail
      }
    }
    None => abort("no marker")
  }
  assert_false(path.is_empty())
  let saved = @sys.read_text_lossy(path) catch { err => abort(err.to_string()) }
  let saved_lines = split_all_lines(saved.trim().to_owned())
  assert_eq(saved_lines.length(), 3000)
  assert_eq(saved_lines[0], "line-1")
  assert_eq(saved_lines[2999], "line-3000")
  @fs.remove(path) catch { _ => () }
}

///|
async test "T1/T2：bash 默认超时触发，文案平台分支正确" {
  // F3：超时路径只要有产出就保留输出文件（目录里的文件数不减）。
  let out_dir = @sys.shell_output_dir() catch {
    err => abort("shell_output_dir failed: " + err.to_string())
  }
  let before = @sys.readdir(out_dir, include_hidden=true) catch { _ => [] }
  let t0 = @async.now()
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"sleep 5\"}",
  }, default_timeout_seconds=1)
  let elapsed = @async.now() - t0
  let text = @message.contents_text(outcome.content)
  assert_eq(outcome.is_error, true)
  assert_true(text.contains("timed out after 1 seconds"))
  assert_true(text.contains("background"))
  assert_true(text.contains("timeout"))
  assert_true(elapsed < 4000)
  // 平台分支（T2）：都说实话 —— 停了什么、后台怎么办、两条出路。
  assert_true(text.contains("pass \"timeout\""))
  if is_windows_env(@env.get_env_vars()) {
    assert_true(text.contains("including background jobs, were stopped"))
    assert_true(text.contains("detached from the shell"))
  } else {
    assert_true(text.contains("left running"))
    assert_true(text.contains("poll the output file"))
  }
  // 无产出的超时：文件已删，目录不增（本用例不新增留存文件）。
  let after = @sys.readdir(out_dir, include_hidden=true) catch { _ => [] }
  assert_eq(after.length(), before.length())
}

///|
async test "T3：单次 timeout 压过默认超时" {
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"sleep 1.5; echo late\",\"timeout\":5}",
  }, default_timeout_seconds=1)
  assert_eq(outcome.is_error, false)
  assert_true(@message.contents_text(outcome.content).contains("late"))
}

///|
async test "T4：非法单次 timeout 不回落默认，大声失败" {
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"echo hi\",\"timeout\":0}",
  }, default_timeout_seconds=1)
  assert_eq(outcome.is_error, true)
  assert_true(@message.contents_text(outcome.content).contains("Invalid timeout"))
}

///|
async test "T5：耗时附注只在 ≥ 阈值出现，非零退出保留既有句子" {
  let slow = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"sleep 1.3; echo done\"}",
  }, slow_notice_seconds=1)
  assert_true(@message.contents_text(slow.content).contains("[took "))
  let fast = execute(".", {
    id: "2",
    name: "bash",
    arguments: "{\"command\":\"echo quick\"}",
  })
  assert_false(@message.contents_text(fast.content).contains("[took"))
  let failed = execute(".", {
    id: "3",
    name: "bash",
    arguments: "{\"command\":\"exit 3\"}",
  })
  let text = @message.contents_text(failed.content)
  assert_eq(failed.is_error, true)
  assert_true(text.contains("exited with code 3"))
  assert_false(text.contains("[took"))
}

///|
test "T17：definitions_for 反映传入的默认超时，默认值是 300；0 关闭时文案如实" {
  let customized = definitions_for(["bash"], shell_default_timeout_seconds=600)
  assert_eq(customized.length(), 1)
  assert_true(customized[0].description.contains("600"))
  assert_true(customized[0].parameters.contains("600"))
  let default = definitions_for(["bash"])
  assert_true(default[0].description.contains("300"))
  assert_true(default[0].parameters.contains("300"))
  assert_false(default[0].parameters.contains("no default limit"))
  // F2：配置为 0（显式关闭）时不能出现 "time out after 0s"，如实说无默认。
  let disabled = definitions_for(["bash"], shell_default_timeout_seconds=0)
  assert_false(disabled[0].description.contains("time out after 0s"))
  assert_true(disabled[0].description.contains("no default timeout"))
  assert_true(disabled[0].parameters.contains("no default limit"))
  assert_false(disabled[0].parameters.contains("(default 0"))
  // 默认（300）配置仍然不出现这些关闭措辞。
  assert_false(default[0].description.contains("no default timeout"))
  assert_false(default[0].parameters.contains("no default limit"))
}

///|
async test "T11：后台进程不拖住调用（sleep 3 & 立即返回）" {
  let t0 = @async.now()
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"sleep 3 & echo started\"}",
  })
  let elapsed = @async.now() - t0
  assert_eq(outcome.is_error, false)
  assert_true(@message.contents_text(outcome.content).contains("started"))
  assert_true(elapsed < 2500)
}

///|
async test "T12：调用返回后后台进程继续写同一个输出文件" {
  let cwd = "_build/tools-t12"
  remove_dir(cwd)
  @fs.mkdir(cwd, recursive=true)
  // 输出故意超限：文件按保留规则留在盘上，标记给出路径；后台子壳在
  // +1s 往同一个 inode 追加 bg-line（改前 SIGPIPE，两样都没有）。
  let command = "i=0; while [ $i -le 3000 ]; do echo fill-$i; i=$((i+1)); done; (sleep 1; echo bg-line; echo survived > marker.txt) & echo started"
  let outcome = execute(cwd, {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"" + command + "\"}",
  })
  assert_eq(outcome.is_error, false)
  let text = @message.contents_text(outcome.content)
  assert_true(text.contains("started"))
  assert_false(text.contains("bg-line"))
  let marker = find_truncation_marker(text)
  assert_true(marker is Some(_))
  let path = marker_path_of(marker.unwrap_or(""))
  assert_false(path.is_empty())
  @async.sleep(2500)
  let file = @sys.read_text_lossy(path) catch {
    err => abort("output file unreadable: " + err.to_string())
  }
  assert_true(file.contains("started"))
  assert_true(file.contains("bg-line"))
  assert_true((@sys.exists(cwd + "/marker.txt") catch { _ => false }))
  @fs.remove(path) catch { _ => () }
  remove_dir(cwd)
}

///|
/// 标记文本里的完整输出路径（T10 / T12 共用）。
fn marker_path_of(marker : String) -> String {
  let at = match marker.find("full output") {
    Some(at) => at
    None => return ""
  }
  let rest = marker[at + "full output".length():].to_owned()
  let colon = match rest.find(": ") {
    Some(colon) => colon
    None => return ""
  }
  let tail = rest[colon + 2:].to_owned()
  match tail.find(";") {
    Some(semi) => tail[:semi].to_owned()
    None => tail
  }
}

///|
async test "T13：超时不杀静默后台（平台分支各自如实断言）" {
  let cwd = "_build/tools-t13"
  remove_dir(cwd)
  @fs.mkdir(cwd, recursive=true)
  let outcome = execute(cwd, {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"(sleep 2; echo alive > m2.txt) > /dev/null 2>&1 & sleep 30\",\"timeout\":1}",
  })
  let text = @message.contents_text(outcome.content)
  assert_eq(outcome.is_error, true)
  assert_true(text.contains("timed out"))
  @async.sleep(2500)
  if is_windows_env(@env.get_env_vars()) {
    // Windows 整树被杀：后台也不存活；文案明说。
    assert_true(text.contains("including background jobs, were stopped"))
    assert_false((@sys.exists(cwd + "/m2.txt") catch { _ => false }))
  } else {
    // Unix 只杀前台：静默后台活着，把文件写出来了。
    assert_true(text.contains("left running"))
    assert_true((@sys.exists(cwd + "/m2.txt") catch { _ => false }))
  }
  remove_dir(cwd)
}

///|
async test "T22：输出文件保留规则 —— 未截断不留文件，截断保留且标记指向它" {
  // 未截断：结果没有标记，调用收尾文件已被删（目录里的文件数不增）。
  let dir = @sys.shell_output_dir() catch {
    err => abort("shell_output_dir failed: " + err.to_string())
  }
  let before = @sys.readdir(dir, include_hidden=true) catch { _ => [] }
  let quiet = execute(".", { id: "1", name: "bash", arguments: "{\"command\":\"echo hi\"}" })
  assert_eq(quiet.is_error, false)
  assert_false(@message.contents_text(quiet.content).contains(" omitted"))
  let after = @sys.readdir(dir, include_hidden=true) catch { _ => [] }
  assert_eq(after.length(), before.length())
  // 截断：标记里的路径就是留存的那份完整输出。
  let outcome = execute(".", {
    id: "2",
    name: "bash",
    arguments: "{\"command\":\"" + long_output_command("row-", 3000) + "\"}",
  })
  let text = @message.contents_text(outcome.content)
  let marker = find_truncation_marker(text).unwrap_or("")
  assert_true(marker.contains(" omitted"))
  let path = marker_path_of(marker)
  assert_true((@sys.exists(path) catch { _ => false }))
  @fs.remove(path) catch { _ => () }
}

///|
/// 一个带换行的测试文件内容。
fn e2e_text() -> String {
  "alpha\nbeta\ngamma\n"
}

///|
async fn remove_dir(path : String) -> Unit {
  @fs.rmdir(path, recursive=true) catch {
    _ => ()
  }
}

///|
async test "write → read → edit → ls → grep → find → bash 全链路" {
  let cwd = "_build/tools-e2e"
  remove_dir(cwd)
  @fs.mkdir(cwd, recursive=true)
  let write = execute(cwd, {
    id: "1",
    name: "write",
    arguments: "{\"path\":\"notes.txt\",\"content\":\"alpha\\nbeta\\ngamma\\n\"}",
  })
  assert_eq(
    @message.contents_text(write.content),
    "Successfully wrote to notes.txt",
  )
  assert_eq(write.is_error, false)

  let read = execute(cwd, {
    id: "2",
    name: "read",
    arguments: "{\"path\":\"notes.txt\"}",
  })
  assert_eq(read.is_error, false)
  assert_eq(@message.contents_text(read.content), e2e_text())

  // offset / limit：1-indexed。
  let slice = execute(cwd, {
    id: "3",
    name: "read",
    arguments: "{\"path\":\"notes.txt\",\"offset\":2,\"limit\":1}",
  })
  let slice_text = @message.contents_text(slice.content)
  assert_true(slice_text.has_prefix("beta"))
  assert_true(slice_text.contains("more lines in file"))

  let edit = execute(cwd, {
    id: "4",
    name: "edit",
    arguments: "{\"path\":\"notes.txt\",\"edits\":[{\"oldText\":\"beta\",\"newText\":\"BETA\"}]}",
  })
  assert_eq(edit.is_error, false)
  let after = execute(cwd, {
    id: "5",
    name: "read",
    arguments: "{\"path\":\"notes.txt\"}",
  })
  assert_true(@message.contents_text(after.content).contains("BETA"))

  // 不唯一的 oldText 必须被拒绝（pi 的同一条规则）。
  let duplicate = execute(cwd, {
    id: "6",
    name: "edit",
    arguments: "{\"path\":\"notes.txt\",\"edits\":[{\"oldText\":\"a\",\"newText\":\"z\"}]}",
  })
  assert_eq(duplicate.is_error, true)

  @fs.mkdir(cwd + "/sub", recursive=true)
  @fs.write_file(cwd + "/.hidden", "x")
  let ls = execute(cwd, { id: "7", name: "ls", arguments: "{}", })
  let listing = @message.contents_text(ls.content)
  assert_true(listing.contains("notes.txt"))
  assert_true(listing.contains("sub/"))
  assert_true(listing.contains(".hidden"))

  let grep = execute(cwd, {
    id: "8",
    name: "grep",
    arguments: "{\"pattern\":\"BETA\",\"path\":\".\"}",
  })
  let grep_text = @message.contents_text(grep.content)
  assert_eq(grep.is_error, false)
  assert_true(grep_text.contains("notes.txt"))

  // 直接搜一个文件（不是目录），路径按 basename 输出。
  let grep_file = execute(cwd, {
    id: "8b",
    name: "grep",
    arguments: "{\"pattern\":\"BETA\",\"path\":\"notes.txt\"}",
  })
  let grep_file_text = @message.contents_text(grep_file.content)
  assert_eq(grep_file.is_error, false)
  assert_true(grep_file_text.has_prefix("notes.txt:2: "))

  // context：前后各一行，用 '-' 分隔；匹配行用 ':'。
  let grep_context = execute(cwd, {
    id: "8c",
    name: "grep",
    arguments: "{\"pattern\":\"BETA\",\"context\":1}",
  })
  let context_text = @message.contents_text(grep_context.content)
  assert_true(context_text.contains("-1- alpha"))
  assert_true(context_text.contains(":2: BETA"))
  assert_true(context_text.contains("-3- gamma"))

  let find = execute(cwd, {
    id: "9",
    name: "find",
    arguments: "{\"pattern\":\"*.txt\",\"path\":\".\"}",
  })
  assert_eq(find.is_error, false)
  assert_true(@message.contents_text(find.content).contains("notes.txt"))

  let bash = execute(cwd, {
    id: "10",
    name: "bash",
    arguments: "{\"command\":\"printf tool-ok\"}",
  })
  let bash_text = @message.contents_text(bash.content)
  assert_eq(bash.is_error, false)
  assert_true(bash_text.contains("tool-ok"))

  // 非零退出码是「错误结果」，不是异常。
  let failing = execute(cwd, {
    id: "11",
    name: "bash",
    arguments: "{\"command\":\"exit 3\"}",
  })
  assert_eq(failing.is_error, true)
  assert_true(
    @message.contents_text(failing.content).contains("exited with code 3"),
  )

  remove_dir(cwd)
}

///|
async test "bash 能拿到 PI_* 会话环境变量" {
  let env : Map[String, String] = Map([])
  env["PI_MODEL"] = "m-1"
  let outcome = execute(
    ".",
    {
      id: "1",
      name: "bash",
      arguments: "{\"command\":\"printf %s \\\"$PI_MODEL\\\"\"}",
    },
    env~,
  )
  assert_eq(@message.contents_text(outcome.content), "m-1")
}

///|
async test "未启用的工具不可执行（与 pi 的执行侧过滤一致）" {
  let outcome = execute(
    ".",
    { id: "1", name: "bash", arguments: "{\"command\":\"printf nope\"}", },
    enabled=["read"],
  )
  assert_eq(outcome.is_error, true)
  assert_true(@message.contents_text(outcome.content).contains("未知工具"))
}

///|
async test "bash 流式进度：命令结束前就能看到中间输出" {
  let snapshots : Array[String] = []
  let outcome = execute(
    ".",
    {
      id: "1",
      name: "bash",
      arguments: "{\"command\":\"printf first; printf E >&2; sleep 0.35; printf second\"}",
    },
    on_progress=async fn(blocks) {
      snapshots.push(@message.contents_text(blocks))
    },
  )
  assert_eq(outcome.is_error, false)
  // stdout / stderr 合并到同一个管道，顺序就是命令写的顺序。
  assert_eq(@message.contents_text(outcome.content), "firstEsecond")
  // 第一段在 sleep 之前就应到达，第二段在它之后。
  assert_true(snapshots.length() >= 2)
  assert_true(snapshots[0].contains("first"))
  assert_true(snapshots[snapshots.length() - 1].contains("second"))
}

///|
async test "bash 超时：保留已经产生的输出" {
  // 超时给足余量（重负载下 spawn + 管道建立可能吃掉几百毫秒），
  // 要测的是「超时后部分输出还在」，不是 spawn 速度。
  // F3：有产出的超时同时保留输出文件（目录里多一个文件）—— Unix 文案
  // 承诺后台任务仍在往它写，删了承诺就不成立。
  let out_dir = @sys.shell_output_dir() catch {
    err => abort("shell_output_dir failed: " + err.to_string())
  }
  let before = @sys.readdir(out_dir, include_hidden=true) catch { _ => [] }
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"printf began; sleep 3\",\"timeout\":1.0}",
  })
  let text = @message.contents_text(outcome.content)
  assert_eq(outcome.is_error, true)
  assert_true(text.contains("began"))
  assert_true(text.contains("timed out"))
  let after = @sys.readdir(out_dir, include_hidden=true) catch { _ => [] }
  assert_eq(after.length(), before.length() + 1)
}

///|
async test "未知工具与坏参数都落成错误结果" {
  let unknown = execute(".", { id: "1", name: "nope", arguments: "{}", })
  assert_eq(unknown.is_error, true)
  assert_true(@message.contents_text(unknown.content).contains("未知工具"))

  let bad_json = execute(".", { id: "2", name: "read", arguments: "{not json", })
  assert_eq(bad_json.is_error, true)

  let missing = execute(".", { id: "3", name: "read", arguments: "{}", })
  assert_eq(missing.is_error, true)
  assert_true(@message.contents_text(missing.content).contains("path"))
}

///|
async test "edit 保留 CRLF 与 BOM，read 把图片变成 image 块" {
  let cwd = "_build/tools-encoding"
  remove_dir(cwd)
  @fs.mkdir(cwd, recursive=true)
  @fs.write_file(cwd + "/crlf.txt", "\u{feff}one\r\ntwo\r\n")
  let edit = execute(cwd, {
    id: "1",
    name: "edit",
    arguments: "{\"path\":\"crlf.txt\",\"edits\":[{\"oldText\":\"two\",\"newText\":\"TWO\"}]}",
  })
  assert_eq(edit.is_error, false)
  let data = @fs.read_file(cwd + "/crlf.txt")
  assert_eq(@utf8.decode_lossy(data.binary()), "\u{feff}one\r\nTWO\r\n")

  @fs.write_file(cwd + "/tiny.png", "not-a-real-png")
  let image = execute(cwd, {
    id: "2",
    name: "read",
    arguments: "{\"path\":\"tiny.png\"}",
  })
  assert_eq(image.is_error, false)
  assert_eq(image.content.length(), 2)
  let note = @message.content_text(image.content[0])
  assert_true(note.contains("image/png"))
  match image.content[1] {
    @message.Image(url) => assert_true(url.has_prefix("data:image/png;base64,"))
    _ => abort("expected an image block")
  }
  remove_dir(cwd)
}

///|
async test "powershell：Windows 上能跑，其它平台给明确错误" {
  let windows = is_windows_env(@env.get_env_vars())
  let outcome = execute(".", {
    id: "1",
    name: "powershell",
    arguments: "{\"command\":\"Write-Output ps-ok\"}",
  })
  let text = @message.contents_text(outcome.content)
  if windows {
    assert_eq(outcome.is_error, false)
    assert_true(text.contains("ps-ok"))
  } else {
    assert_eq(outcome.is_error, true)
    assert_true(text.contains("only available on Windows"))
  }
}

///|

///|
// ── async safety：运行中的 shell 进程响应中断 ──
//
// should_abort 查到真值时：进程被杀、结果带「用户中断」且 is_error，
// 而不是等 sleep 跑完才返回。这是 vHarness 语义里「取消撤销运行中的效果」
// 在 pi-moon 的落点：Esc 必须能掐死一个 10 分钟的命令。

///|
async test "bash：should_abort 中途查到真值，进程被杀、快速返回" {
  // 先验证这条命令本来能跑（平台无关的守护：没有 bash 时跳过断言，只保不崩）。
  let probe = execute(".", {
    id: "probe",
    name: "bash",
    arguments: "{\"command\":\"echo ok\"}",
  })
  if probe.is_error {
    return
  }
  let mut killed = false
  let outcome = execute(".", {
    id: "1",
    name: "bash",
    arguments: "{\"command\":\"echo started && sleep 30\"}",
  }, should_abort=fn() {
    // 第一次查（起跑前）不中断；之后查到的都是真 —— 模拟用户在命令
    // 跑起来之后按了 Esc。
    if killed {
      true
    } else {
      killed = true
      false
    }
  })
  let text = @message.contents_text(outcome.content)
  assert_eq(outcome.is_error, true)
  assert_true(text.contains("用户中断"))
}

///|
test "M-C/T16：指引只剩两行，细节用法不再进 prompt" {
  let bash = prompt_guidelines("bash").join("\n")
  // 预算：两行指引合计 ≤ 400 字符（固定开销对账的口径）。
  assert_true(bash.length() <= 400)
  assert_true(bash.contains("PI_MOON_SESSION"))
  assert_true(bash.contains("PI_MOON_BIN"))
  assert_true(bash.contains("session"))
  // 细节用法只活在技能全文里，prompt 不再重复（措辞锁定：不说 trace JSONL；
  // jsonpath 子集语法与 patch 形状不进 prompt —— 只留 --jsonpath 这个词的指引）。
  assert_false(bash.contains("[?(@."))
  assert_false(bash.contains("insert_after"))
  assert_false(bash.contains("written:true"))
  assert_false(bash.contains("trace JSONL"))
  let pwsh = prompt_guidelines("powershell").join("\n")
  assert_true(pwsh.contains("PI_MOON_SESSION"))
  assert_true(pwsh.contains("session"))
}
