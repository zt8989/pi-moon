// ExtSelection：`--ext` 的解析与名单匹配（纯逻辑），以及 prepare 级的
// select 行为（None 零发现 / 名单过滤 / 去重后的赢家）。后者摸真实文件
// 系统与宿主进程，与 ext_wbtest 同规只跑 native。
//
// 「证明没有起宿主」的手法：把 PI_MOON_BUN 指到一个不存在的路径（路径里
// 不带 bun 字样，find_bun 会优先取它）—— 若代码路径碰到了 find_bun 之后
// 的 spawn，会留下「装载扩展 … 失败：…」诊断，diagnostics 的断言能抓到。
// 用例末尾把环境变量恢复原值。

///|
/// T3–T6 共用夹具：与 prepare_wbtest 第一条相同的三件套 + 假 node_modules
/// marker。返回 agent 目录（同时当 cwd）。
async fn startup_fixture() -> String {
  let root = host_root()
  put(
    root +
    "/install/releases/0.0.0-test/node_modules/@earendil-works/pi-coding-agent/package.json",
    "{}",
  )
  put(
    root + "/extensions/cmd.js",
    "export default function (pi) { pi.registerCommand('hi', { description: 'cmd', handler: async () => 'ok' }) }\n",
  )
  put(
    root + "/extensions/probe.js",
    "export default function (pi) { pi.registerTool({ name: 'probe_tool', description: '' }) }\n",
  )
  put(root + "/extensions/quiet.ts", "export default function (pi) { void pi }\n")
  root
}

///|
fn set_bogus_bun() -> String? {
  let saved = @env.get_env_var("PI_MOON_BUN")
  @env.set_env_var("PI_MOON_BUN", "/nonexistent/no-such-host-binary")
  saved
}

///|
fn restore_bun(saved : String?) -> Unit {
  match saved {
    Some(value) => @env.set_env_var("PI_MOON_BUN", value)
    None => @env.unset_env_var("PI_MOON_BUN")
  }
}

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

///|
async test "prepare：select=None 零发现零进程（bogus bun 也不碰）" {
  let root = startup_fixture()
  let saved = set_bogus_bun()
  let startup = prepare_at_startup(root, root, select=None)
  restore_bun(saved)
  // None 连 plan() 都不进：available 保持 true（不是「宿主坏了」），
  // 没有名字、没有运行期、没有可用项，也没有任何诊断。
  assert_true(startup.available)
  assert_eq(startup.names, [])
  assert_true(startup.runtime.is_empty())
  assert_eq(startup.unmatched, [])
  assert_eq(startup.discovered, [])
  assert_eq(startup.diagnostics, [])
}

///|
async test "prepare：未知名在起宿主之前报 unmatched，零进程" {
  let root = startup_fixture()
  let saved = set_bogus_bun()
  let startup = prepare_at_startup(root, root, select=Named(["nope", "probe"]))
  restore_bun(saved)
  assert_eq(startup.unmatched, ["nope"])
  assert_eq(startup.discovered, ["cmd.js", "probe.js", "quiet.ts"])
  assert_eq(startup.names, [])
  assert_true(startup.runtime.is_empty())
  // 校验发生在任何宿主起来之前：没有「装载 / 失败」类诊断（plan 的跳过 /
  // 重名诊断不在本夹具，这里 diagnostics 应为空）。
  assert_false(
    startup
    .diagnostics
    .any(fn(d) { d.contains("失败") || d.contains("装载") }),
  )
}

///|
async test "prepare：select=Named 只装选中的，未选中的连诊断都没有" {
  let root = startup_fixture()
  let startup = prepare_at_startup(root, root, select=Named(["probe"]))
  if !startup.available {
    // 缺 bun / 缺模块：环境缺失，不是回归。
    return
  }
  assert_eq(startup.names, ["probe"])
  assert_eq(startup.labels, ["probe.js"])
  assert_eq(startup.unmatched, [])
  assert_true(startup.runtime.owns("probe_tool"))
  assert_false(startup.runtime.owns("hi"))
  // cmd / quiet 根本没被装：既有的「收掉」诊断不应该出现。
  assert_false(startup.diagnostics.any(fn(d) { d.contains("只注册了斜杠命令") }))
  assert_false(startup.diagnostics.any(fn(d) { d.contains("没注册任何工具") }))
  startup.runtime.close()
}

///|
async test "prepare：select=All 与旧默认行为逐字等价" {
  let root = startup_fixture()
  let startup = prepare_at_startup(root, root, select=All)
  if !startup.available {
    return
  }
  assert_eq(startup.names, ["cmd", "probe", "quiet"])
  assert_eq(startup.labels, ["cmd.js", "probe.js", "quiet.ts"])
  assert_eq(startup.unmatched, [])
  assert_eq(startup.discovered, ["cmd.js", "probe.js", "quiet.ts"])
  startup.runtime.close()
}

///|
async test "prepare：名单作用在去重之后，同名只装赢家" {
  let root = host_root()
  put(
    root +
    "/install/releases/0.0.0-test/node_modules/@earendil-works/pi-coding-agent/package.json",
    "{}",
  )
  // 同名 demo：user 的单文件赢，包里的 demo/ 输。
  put(
    root + "/extensions/demo.ts",
    "export default function (pi) { pi.registerTool({ name: 'user_demo_tool', description: '' }) }\n",
  )
  put(
    root + "/npm/node_modules/demo-pkg/demo/index.js",
    "export default function (pi) { pi.registerTool({ name: 'pkg_demo_tool', description: '' }) }\n",
  )
  let packages : Array[PackageExtension] = [
    {
      package: "demo-pkg",
      dir: root + "/npm/node_modules/demo-pkg",
      entry: "demo",
    },
  ]
  let startup = prepare_at_startup(root, root, select=Named(["demo"]), packages~)
  if !startup.available {
    return
  }
  assert_eq(startup.names, ["demo"])
  assert_eq(startup.labels, ["demo.ts"])
  assert_eq(startup.unmatched, [])
  assert_true(startup.runtime.owns("user_demo_tool"))
  assert_false(startup.runtime.owns("pkg_demo_tool"))
  startup.runtime.close()
}
