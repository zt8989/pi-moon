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
