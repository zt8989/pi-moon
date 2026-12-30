// 段内匹配的纯逻辑：两端同码，不需要碰文件系统。

///|
test "glob 段内匹配：星号与问号" {
  assert_true(match_segment("*.mbt", "moon.pkg.mbt"))
  assert_true(match_segment("*.mbt", ".gitignore.mbt"))
  assert_false(match_segment("*.mbt", "moon.pkg"))
  assert_true(match_segment("?.mbt", "a.mbt"))
  assert_false(match_segment("?.mbt", "ab.mbt"))
  assert_true(match_segment("a*c", "abc"))
  assert_true(match_segment("a*c", "ac"))
  assert_false(match_segment("a*c", "abcd"))
  assert_true(match_segment("*", "anything"))
  assert_false(match_segment("", "x"))
  assert_true(match_segment("", ""))
}

///|
test "glob 段内匹配：字符集" {
  assert_true(match_segment("[abc].mbt", "a.mbt"))
  assert_true(match_segment("[abc].mbt", "c.mbt"))
  assert_false(match_segment("[abc].mbt", "d.mbt"))
  assert_true(match_segment("[a-c].mbt", "b.mbt"))
  assert_false(match_segment("[a-c].mbt", "z.mbt"))
  assert_true(match_segment("[!abc].mbt", "z.mbt"))
  assert_false(match_segment("[!abc].mbt", "a.mbt"))
  assert_true(match_segment("[!a-c]*", "zebra"))
  assert_false(match_segment("[!a-c]*", "bear"))
  // 未闭合的 `[` 当字面量。
  assert_true(match_segment("[abc", "[abc"))
}

///|
test "glob 路径切段" {
  assert_eq(split_path_segments("src/**/*.mbt"), ["src", "**", "*.mbt"])
  assert_eq(split_path_segments("./src//x.mbt"), ["src", "x.mbt"])
  assert_eq(split_path_segments(""), [])
}

///|
test "m-2：self_exe_path_from_argv0 —— 含路径原样，裸名字 / 空 → 空串" {
  assert_eq(self_exe_path_from_argv0("/opt/x/pi-moon.exe"), "/opt/x/pi-moon.exe")
  assert_eq(self_exe_path_from_argv0("./build/pi-moon"), "./build/pi-moon")
  assert_eq(self_exe_path_from_argv0("C:\\x\\pi-moon.exe"), "C:\\x\\pi-moon.exe")
  assert_eq(self_exe_path_from_argv0("pi-moon"), "")
  assert_eq(self_exe_path_from_argv0("pi-moon.exe"), "")
  assert_eq(self_exe_path_from_argv0(""), "")
}

///|
test "m-2：path_candidates —— 按 PATH 顺序出候选；空段当当前目录；无 PATH / 空名字 → 空" {
  // 真实场景：PATH=/tmp/r4-cli:$PATH pi-moon -p …，argv[0] = "pi-moon"。
  assert_eq(
    path_candidates("pi-moon", Some("/a/bin:/b/bin:/c/bin")),
    ["/a/bin/pi-moon", "/b/bin/pi-moon", "/c/bin/pi-moon"],
  )
  // 空 PATH 段 = 当前目录（与 shell 一致）。
  assert_eq(path_candidates("pi-moon", Some(":/usr/bin")), ["./pi-moon", "/usr/bin/pi-moon"])
  assert_eq(path_candidates("pi-moon", None), [])
  assert_eq(path_candidates("pi-moon", Some("")), [])
  assert_eq(path_candidates("", Some("/a")), [])
}

///|
test "R5-m5：path_candidates 认 Windows 的 ; 分隔与盘符；相对 argv0 由 resolved realpath" {
  // Windows PATH：`;` 分隔，盘符里的冒号不再切碎目录。
  assert_eq(
    path_candidates("pi-moon.exe", Some("C:\\Windows\\System32;C:\\Tools")),
    ["C:\\Windows\\System32\\pi-moon.exe", "C:\\Tools\\pi-moon.exe"],
  )
  // Windows 段用 / 也照常拼（API 两头都认）。
  assert_eq(
    path_candidates("pi-moon.exe", Some("C:/Tools;D:/x")),
    ["C:/Tools/pi-moon.exe", "D:/x/pi-moon.exe"],
  )
  // Unix 口径不受影响；含 `;` 才切 Windows 模式。
  assert_eq(
    path_candidates("pi-moon", Some("/a/bin:/b/bin")),
    ["/a/bin/pi-moon", "/b/bin/pi-moon"],
  )
  // Windows 空段 = 当前目录。
  assert_eq(path_candidates("pi-moon.exe", Some(";C:\\x")), ["./pi-moon.exe", "C:\\x\\pi-moon.exe"])
}

///|
test "R6-m1：path_candidates 改盘符判定 —— Windows 单段不切碎，Unix 含 ; 不误判" {
  // Windows 单段 PATH（无 `;`）：修前被 `:` 切碎（C/pi-moon.exe |
  // \Windows\System32/pi-moon.exe），修后整段一个候选。
  assert_eq(
    path_candidates("pi-moon.exe", Some("C:\\Windows\\System32")),
    ["C:\\Windows\\System32\\pi-moon.exe"],
  )
  // Unix 目录名含 `;`：修前被误判 Windows（/opt/a/pi-moon | b:/usr/bin/pi-moon），
  // 修后按 Unix 口径切分。
  assert_eq(
    path_candidates("pi-moon", Some("/opt/a;b:/usr/bin")),
    ["/opt/a;b/pi-moon", "/usr/bin/pi-moon"],
  )
  // 空首段的 Windows PATH 仍认（`;C:\x` 形状不回退）。
  assert_eq(
    path_candidates("pi-moon.exe", Some(";C:\\x;D:\\y")),
    ["./pi-moon.exe", "C:\\x\\pi-moon.exe", "D:\\y\\pi-moon.exe"],
  )
  // Unix 空首段不受影响。
  assert_eq(
    path_candidates("pi-moon", Some(":/usr/bin")),
    ["./pi-moon", "/usr/bin/pi-moon"],
  )
  // 全空段：按 `:` 切出来是一段非空串，原样当目录名。
  assert_eq(path_candidates("pi-moon", Some(";;")), [";;/pi-moon"])
  assert_eq(path_candidates("pi-moon", Some("x")), ["x/pi-moon"])
}
