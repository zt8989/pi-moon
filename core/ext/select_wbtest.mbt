// ExtSelection：`--ext` 的解析与名单匹配（纯逻辑）。
//
// 后续 prepare 级用例（select=None / 名单过滤 / 去重后的赢家）也在本文件：
// 它们摸真实文件系统与宿主进程，与 ext_wbtest 同规只跑 native。

///|
test "ExtSelection::parse：all / none 字面、名单 trim 去空去重保序、空值报错" {
  // 空 / 纯空白：参数错误（与「缺值」区分）。
  match ExtSelection::parse("") {
    Err(_) => ()
    Ok(_) => fail("空串应为 Err")
  }
  match ExtSelection::parse("  ") {
    Err(_) => ()
    Ok(_) => fail("纯空白应为 Err")
  }
  // 保留字面（区分大小写）。
  assert_eq(ExtSelection::parse("all"), Ok(All))
  assert_eq(ExtSelection::parse("none"), Ok(None))
  // "ALL" 不是保留字，是名单里的一个名字。
  assert_eq(ExtSelection::parse("ALL"), Ok(Named(["ALL"])))
  // trim、去空段、去重、保序。
  assert_eq(ExtSelection::parse("a, b,,a"), Ok(Named(["a", "b"])))
  // 只有逗号 = 空名单 = 错误。
  match ExtSelection::parse(",") {
    Err(_) => ()
    Ok(_) => fail("只有逗号应为 Err")
  }
}

///|
test "ExtSelection::matches：名与标签精确相等，区分大小写，无前缀" {
  let file : ExtSource = {
    name: "demo",
    path: "/tmp/ext/demo.ts",
    dir: "/tmp/ext",
    origin: Project,
  }
  // 按名命中。
  assert_true(ExtSelection::Named(["demo"]).matches(file))
  // 按标签命中（单文件标签带后缀）。
  assert_true(ExtSelection::Named(["demo.ts"]).matches(file))
  // 包来源：名（入口去后缀）与标签（包名:相对路径）都能命中。
  let pkg : ExtSource = {
    name: "bundle",
    path: "/tmp/npm/node_modules/pi-subagents/bundle/index.js",
    dir: "/tmp/npm/node_modules/pi-subagents/bundle",
    origin: Package("pi-subagents", "/tmp/npm/node_modules/pi-subagents"),
  }
  assert_true(ExtSelection::Named(["pi-subagents:bundle"]).matches(pkg))
  assert_true(ExtSelection::Named(["bundle"]).matches(pkg))
  // 精确、区分大小写、无前缀 / 通配。
  assert_false(ExtSelection::Named(["dem"]).matches(file))
  assert_false(ExtSelection::Named(["Demo"]).matches(file))
  // None 对任何 source 都不命中；All 恒命中。
  assert_false(ExtSelection::None.matches(file))
  assert_true(ExtSelection::All.matches(file))
  assert_true(ExtSelection::All.matches(pkg))
}
