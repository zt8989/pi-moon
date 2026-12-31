# 扩展：pi 的扩展跑在独立 bun 宿主里

pi 的扩展是 TypeScript 模块，在 pi 进程里跑，拿的是完整的 `ExtensionAPI`。
pi-moon 用的也是同一份扩展、同一份 `@earendil-works/*` 包，但不嵌 JS 引擎：
扩展跑在一个 **独立的 bun 进程**里，两边按行说 JSON。

形状照 magpie（Go 主程序 + Bun 插件宿主子进程）：

```text
pi-moon (MoonBit native)                 ext host (bun)
  发现扩展 ─┐                         ┌─ 打包（Bun.build，命中缓存则跳过）
  算缓存键 ─┼──► spawn bun ──────────►├─ 加载（bun 自己转译 TS）
  起常驻宿主┘   --mode serve（常驻）  ├─ 回传 JSON：工具 / 命令 / 事件钩子
                                     └─ 读 stdin：call 工具 / emit 事件
```

## 为什么是宿主进程，不是嵌引擎

一开始试的是「把 pi 的 `quickjs.wasm` 用 wasm3 嵌进 native 二进制、编译产物存
VM 快照」。能跑，但代价很硬：

| | 嵌 wasm 引擎 | 宿主子进程 |
| --- | --- | --- |
| 同一段 JS（2M 次循环） | 1675 ms | 76 ms（bun/V8 级） |
| 自定义 C | ~1000 行（wasm3 + WASI shim + 快照序列化 + `host_call` 桥） | 0 |
| TypeScript | 得先自己转译，且只能跑纯 JS | bun 直接跑 |
| npm 依赖 | 解析不了 | 用 pi 装机里的 node_modules |
| Node API | 全禁（否则等于没沙盒） | 放行，靠路径白名单 |
| 启动成本 | 恢复 1.3MB 快照 | 起 bun（首次打包较慢，之后 ~50–200ms） |

结论：**宿主外置**。magpie 也是这么做的（`the plugin host quit` / `Bun has no
build for %s` 那些字符串就是它的插件宿主逻辑）。

代价说清楚：运行期依赖 `bun` 可执行文件（找不到就整体关闭扩展，并给一条诊断）。
`jiti` 也不再需要 —— bun 自己转译 TS。

**找 bun 有个 Windows 坑**：npm / nvm 装的 bun 在 PATH 上是个 `.cmd` 垫片，而
`CreateProcess` 不认 `PATHEXT`（`.cmd` 得先进 cmd.exe）—— 直接 spawn `bun`
会失败，表现为「`bun --version` 明明能跑，pi-moon 却说找不到 bun」。所以
`find_bun` 会按候选逐个试 `--version`：`bun` → `bun.exe` →
`%USERPROFILE%\.bun\bin\bun.exe` → PATH 里每个目录下的
`node_modules\bun\bin\bun.exe`（垫片旁边的真 exe）。`PI_MOON_BUN` 随时可以
直接指定。

## 一次启动的时序

0. **开关**（`--ext <all|none|名单>`，缺省 `none`）：默认不装载 —— 不发现、
   不探测 bun、不写缓存、零宿主进程（`prepare_at_startup` 的 `None` 分支在
   发现之前直接返回空结果）。`all` / 名单才进入下面的发现；名单里有对不上
   的名字时启动失败（exit 1，列出可用项）—— 校验发生在任何宿主进程启动
   之前。
1. **发现**（`discover.mbt`）：`<agent dir>/extensions` 与
   `<cwd>/.pi/extensions`，单文件 `.ts/.mts/.cts/.js/.mjs/.cjs` 或
   「目录 + `index.ts`/`index.js`」；`node_modules` 与点开头的目录不递归。
   再加**包声明的扩展**（settings.json `packages` 的包，`package.json` 的
   `"pi".extensions`，core/packages 解析后传入）—— 顺序：显式 `--extension`
   → user → project → 包（本地赢重名）。包来源的横幅标签带包名前缀：
   入口在包根的只剩包名（`@juicesharp/rpiv-ask-user-question`），目录式是
   `pi-subagents:bundle`，子目录源文件是
   `pi-background-tasks:dist/extensions/anthropic-attribution.js`。
2. **缓存键**（`ext.mbt`）：`FNV-1a64(prelude_version ∥ host_cache_version ∥ 源码)`。
   产物落在 `<agent dir>/cache/pi-moon/ext/host/build/<key>.mjs`。
3. **装载**（`serve.mbt`）：`bun <缓存>/ext_host.mjs --mode serve …`。宿主打包
   （缓存未命中才跑）→ 加载 → 把注册表（工具 / 命令 / 事件 / 工具定义）作为
   第一条 `{"event":"ready"}` 行回传，然后**留在那里读 stdin**。
4. **汇总**（`prepare.mbt`）：注册表汇总成 `StartupExt`，里面是**两份东西**：
   - **装载结果**（`names` / `labels`）：宿主装载成功的全部扩展 —— 横幅
     `[Extensions]` 报这一份。没注册任何工具/命令/事件的扩展也在这里
     （「装了什么」就报什么，与 pi 同口径），但宿主进程当场收掉（不白占
     一个 bun），收掉的原因走一条 `[ext]` 诊断；装载失败的（宿主报错）不进
     —— 它没装载，不谎报。
   - **运行期名册**（`ExtRuntime`）：只收注册了工具/事件的会话，`call` /
     `emit` 都走它。
   诊断打到 stderr（`[ext]` 前缀）。

单个扩展失败只留一条诊断，不影响别的扩展，也不挡启动。
**没有单独的一次性装载步骤**：启动这一下就是装载，宿主随后直接进读循环。

## 运行期：`call` 与 `emit`

一个扩展一个常驻宿主进程。两侧说的话都是一行 JSON：

```jsonc
// 调工具
{"op":"call","id":3,"tool":"demo_tool","toolCallId":"call_7","args":{"text":"hi"}}
{"ok":true,"id":3,"result":{"content":[{"type":"text","text":"hi"}]}}

// 派事件（回执里的 results 目前丢弃：钩子是订阅式的）
{"op":"emit","id":4,"event":"turn_end","payload":{"type":"turn_end","turnIndex":1}}
{"ok":true,"id":4,"results":[null]}
```

三条约束：

- **一次只有一条在途请求**：调用点是 effect 里的 `await`，本来就没有并发；
  `id` 只做自检（对不上说明上一轮的响应有剩，抖掉继续等）。
- **`stdout` 是协议通道**：宿主把 `console.*` 与自己的诊断都写成
  `{"event":"log"}` 行；万一张上还有非 JSON 行（扩展直接 `process.stdout.write`、
  bun 自己报错），读的一侧跳过并留作诊断，而不是把会话判死。
- **宿主报 `{"event":"fatal"}` 或提前退出**：当前调用拿到明确错误，会话标死；
  之后的调用立刻失败，不再写一个已经没人的管道。

### 工具

路由在 `run_tools` effect 里（`core/provider/effect.mbt` 的 `ExternalTools`）：

- 名字归扩展 → 宿主跑 `execute`，返回值折成内核的内容块（`text` → `Text`，
  `image` 的 `data`/`mimeType` → data URL），`isError` 决定 `is_error`；
- 名字不归扩展 → `@tools.execute`，八个内置工具照旧。

扩展工具的**启用检查**读 `state.prompt.tools`，与内置工具同一口径：没声明给
模型的工具即使被硬调也只会拿到「未知工具」。

它们**已装载的默认进声明**（pi 里也是扩展自己把工具挂上去）：`--no-tools` 与
`--exclude-tools <name>` 能关掉。扩展本身默认不装载 —— 用 `--ext all` 或
`--ext 名单` 打开（见「一次启动的时序」第 0 步）；`-t` 只替换内置那份，
不移除扩展工具。两组开关正交：`--ext` 决定**有哪些扩展进程**，`-t` /
`-xt` / `--no-tools` 决定**向模型声明什么**。

| 启动参数 | 进程 | 模型看到的工具 | 钩子 / 事件 |
| --- | --- | --- | --- |
| （缺省） | 无宿主 | 平台默认内置（Windows `bash,powershell`；其它 `bash`） | 无 |
| `--ext all` | 每个可装载扩展一个 bun | 内置 + 全部扩展工具 | 有 |
| `--ext a,b` | 只有 a、b | 内置 + a、b 注册的工具 | 只有 a、b 的 |
| `--ext all --no-tools` | 全部 | **无**（`tools=(none)`） | 有 |
| `--ext all -xt demo_tool` | 全部 | 内置 + 除 `demo_tool` 外的扩展工具 | 有 |
| `--ext all -t bash` | 全部 | `bash` + 全部扩展工具（`-t` 只替换内置那份） | 有 |
| `--ext nope` | **无**（校验在起宿主前） | — 启动失败 exit 1 | — |

恢复旧会话时可能带着上次装载的扩展工具声明：本次没有能跑它们的宿主时，
这些名字从声明里去掉并打一行告警（会话文件不动）；需要它们就用 `--ext`
重新装载。

### 事件

`on(event, handler)` 注册的钩子由两侧分别派发：

| 事件 | 谁派发 | 载荷（字段名照 pi，内核没有的不编） |
| --- | --- | --- |
| `turn_start` | 环上的 action 流（`@runtime.EventSink`） | `{type, turnIndex, timestamp}` |
| `turn_end` | 同上 | `{type, turnIndex, timestamp}` |
| `tool_execution_start` | `run_tools` effect，**工具真的跑之前** | `{type, toolCallId, toolName, args}` |
| `tool_execution_end` | 同上，工具跑完 | `{type, toolCallId, toolName, content, isError}` |

`tool_execution_*` **对所有工具都发**（内置的也发）—— pi 就是这个口径，扩展靠它
做审计、脱敏、提醒。`turn_*` 走异步事件汇：归约是同步纯函数，事件在**下一个
effect 边界**按 action 顺序送达（于是 `turn_start` 一定早于它那一回合的 LLM 调用）。

只发给**挂了这个钩子**的会话：没挂的扩展不该为一次空派发付一次往返。
钩子抛错只影响它自己那一格（宿主逐条 try/catch，回执的 `results` 里带
`{error}`），传输错也不掐回合；会话变死之后下一次调用才会报错。

等 `ready` 有 **120s 上限**：首次要跑 `Bun.build`（实测 10s 上下），但宿主卡死
时不该把整个 pi-moon 一起挂在那里。运行期的 `call` 故意**不**设超时 —— 打断
一次工具执行就丢了一条 toolResult，消息序列就不合法了。

## 文件系统白名单

扩展能自由用 `node:fs`，但路径按**允许根目录**过滤：`cwd`、agent 目录、
配置目录（`XDG_CONFIG_HOME`，未设或不绝对时用 `~/.config`）、`TMPDIR`。
越界读写在调用点抛错：

```text
扩展沙盒拒绝读路径 /etc/hosts（只允许 cwd / agent 目录 / 配置目录 / 临时目录）
```

配置目录这一根不是可选项：pi 扩展普遍把配置放在 `<config>/<包名>/config.json`，
而且**注册阶段**就会读 —— `rpiv-ask-user-question` 在 `registerTool` 里同步读
`~/.config/rpiv-ask-user-question/config.json`，保存时还要写。少了它，
这类包表现为「构建成功、import 成功、factory 抛错」（`rpiv-config` 的
`existsSync` 在 try 之外，被拒就是装载失败）—— 与 bun 解析无关。

实现方式有个坑要说清楚：`Bun.build` 的插件**看不到内置模块**
（`node:fs` 在插件之前就被解析成 external 了），所以策略是在**产物后处理**里做的 ——
把产物中的 `node:fs` / `node:fs/promises` / `node:child_process` 导入改指向
`build/policies/*.mjs` 这几个 sidecar，由它们包一层路径检查再转出真模块。
产物很小（几百字节），import 语句是可枚举的文本。

这是 **JS 层的门禁**：挡得住「顺手读了不该读的文件」，挡不住刻意绕过
（动态拼路径、`process.binding`）。真正的 OS 级隔离要平台支持，macOS 上的
`sandbox-exec` 已经不能用（实测直接 `Abort trap: 6`）。

## 产物里的几个坑（都实测踩过）

1. **不能给产物加 `?v=` 查询串**。产物里的裸包 import 要按**产物路径**向上
   找 node_modules，带查询串会把 importer 变成一个找不到的路径 —— 报
   `Cannot find module … from '<path>?v=…'`。产物名就是内容哈希，源码变了
   键就变，不需要额外破缓存。
2. **裸包 import 要改写成绝对路径**。bun 在**进程启动时**就固定了解析根，
   而 `node_modules` 符号链接是启动后才建的（缓存目录是新建的），于是运行期
   import 找不到包 —— 表现为「同样的命令在 shell 里手动跑却正常」。所以构建时
   标 external，构建后按 `modulesDir` 解析成 `file://` 绝对 URL 写回产物。
3. **入口路径在 Windows 上是 `C:\…`**，既不以 `/` 也不以 `.` 开头。构建插件的
   `onResolve` 如果只认这两种，就把入口当裸包 → 解析成绝对路径又标 external，
   `Bun.build` 直接报 `entry point cannot be marked as external`（Linux / macOS
   的入口以 `/` 开头，所以这个坑只在 Windows 上露）。现在用 `path.isAbsolute`
   判。
4. **裸包的解析起点不止一个**。`typebox` 这类包装在
   `@earendil-works/pi-coding-agent/node_modules` 里（pi 自己的依赖），从
   `node_modules` 根 resolve 不到。pi 的扩展在 pi 进程里能 import 到它，是因为
   解析链从 pi 包开始 —— 宿主现在也把 pi 包目录当成第二个起点。

`node_modules` 那层链接只是**兜底**（给运行期自己 `require` 一个包的扩展）：
Windows 上建目录符号链接要特权（Developer Mode / 管理员），普通用户是 EPERM，
所以那里改用 **junction**。

另外 `bunfig.toml` 里关掉了自动安装（`[install] auto = "disable"`）：否则解析
不到的包会被悄悄从 npm 下载，「能不能装」取决于网络而不是这台机器上装了
什么。

## 扩展里能用到什么

宿主给一个与 pi 同名同形状的 `pi` 对象，`registerTool` / `registerCommand` /
`on` 是真实现（注册结果回传给 pi-moon），其余宿主 API 走兜底代理：调用会被
记进 `registry.unsupported` 并返回空操作 —— 少一个渲染钩子不该让整个扩展装不进来。

| API | 状态 |
| --- | --- |
| `registerTool(tool)` | ✅ 注册 + **执行**（`defineTool` 是恒等，`typebox` 是真包） |
| `registerCommand(name, def)` | ✅ 注册（`/name` 入口还没接，见「还没接」） |
| `on(event, handler)` | ✅ 注册 + **派发**（订阅式：不阻断、不改写） |
| `registerEntryRenderer` / `registerFlag` / `registerShortcut` / UI | ⚠️ 兜底空操作，记进 `unsupported` |
| Node API（`fs` / `child_process` / `process` …） | ✅ 可用，路径按白名单 |
| 任意 npm 包 | ✅ 只要 pi 装机的 node_modules 里有 |

**兼容面实测**：pi 官方 `examples/extensions/` 的 70 个单文件示例 **70 个全部
装载成功**（早前「嵌 wasm + 拒绝 Node」的方案是 53 装载 / 17 跳过）。

**真包现状**（2026-11-02 实跑）：`pi-background-tasks` 的两条扩展全功能装载
（注册的工具全部可用）；`pi-web-access` 与 `@juicesharp/rpiv-ask-user-question`
装载正常（后者注册 `ask_user_question`；早前失败是沙箱缺配置根，不是 bun）；
本地 TUI 扩展（orca-* / herdr-*）装载正常。`pi-subagents` 仍装不上，但原因也不是
bun：它在模块顶层用 `import.meta.url` 反推 `../../package.json`，而单文件产物
落在 `build/<key>.mjs`，于是算成 `<hostRoot>/package.json`，import 阶段 ENOENT
（bun 的依赖图与 `file://` 解析都正常 —— 放一份 package.json 就能装）。

## 代码地图

```text
core/rpc/
  rpc.mbt            行协议 RPC（与传输无关）：跨块攒尾巴、log 噪音、一次一条
                     在途、id 自检、fatal 语义；传输经「字节双工」插拔（stdio /
                     TCP / 内存均可），传输错误按值交回（issue #2 从 serve 抽出）
core/ext/
  ext.mbt            类型：来源、装载步骤、缓存键（FNV-1a 64）、工具定义、
                     ExtSelection（--ext 的取值与名单匹配）
  discover.mbt       <agent dir>/extensions、<cwd>/.pi/extensions、--extension
  pi_modules.mbt     找 pi 装机里的 node_modules（宿主解析扩展 import 的包）
  prepare.mbt        启动前的计划（select~ 开关闸在发现之前）+ 起常驻宿主 + 汇总 StartupExt
  host.mbt           宿主一次性装载（`--mode load`）：spawn bun、解析回传 JSON
  serve.mbt          常驻宿主（`--mode serve`）：注册表、call / emit、ExtRuntime；
                     协议本体在 core/rpc，这里做 stdio 适配与错误措辞
  host_script.mbt    宿主脚本（由 scripts/embed-host.mjs 从 host/ext_host.mjs 生成）
  host/ext_host.mjs  宿主脚本源码：Bun.build 缓存、策略 sidecar、JSON-lines RPC
scripts/embed-host.mjs  生成器（改完 .mjs 跑一次）
```

`host_script.mbt` 与 `host/ext_host.mjs` 有同步测试兜底：改了 `.mjs` 忘了重新
生成，`moon test` 会红。`--mode load` 仍然保留（`host_wbtest.mbt` 用它单测
「装载」这一半），产品路径走的是 `--mode serve`。

`serve_wbtest.mbt` 有两类测试：真起 bun + 真扩展（缺 bun 时整组跳过），以及一个
**node 写的假宿主** —— 协议层（跨块拼行、跳过 `log` 噪音、`id` 自检、`fatal`）
与 bun 无关，不该因为「这台机器没装 bun」而完全没有覆盖。

## 还没接

1. **钩子的改写 / 阻断语义**：pi 的 `tool_call` 能改参数甚至拦下调用，
   `tool_result` 能改输出、`context` 能换上下文。这里只做到**通知**（发了事件、
   收了回执就丢），改不了任何东西。要用这些语义得先决定「改谁的状态」——
   那是 reducer 的活，不是事件钩子的活。
2. **斜杠命令**：`registerCommand` 注册了，但 REPL / TUI 还没有 `/name` 入口。
3. **扩展工具的进度流**：`ToolProgress` 只有内置 shell 有；扩展工具的中间输出
   目前只能等最终结果。
4. **宿主日志**：扩展的 `console.*` 走协议 `log` 行收进会话诊断（保留最近几条），
   只有传输失败时才会被带出来 —— 想边跑边看，现在得靠扩展自己写文件。
5. **宿主回收**：没有 kill 通道（native 侧只拿到 pid，不跨平台发信号）。收尾靠
   关 stdin 让宿主自己退；扩展卡死在 `execute` 里时，这一次调用会一直等下去。
6. **产物清理**：源码改了会换键，旧产物没人删（`build/` 会缓慢变大）。
7. **沙盒强度**：JS 层白名单，不是 OS 级隔离（见上）。

## 手动试

```bash
mkdir -p .pi/extensions
cat > .pi/extensions/demo.ts <<'TS'
import { defineTool, type ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
const tool = defineTool({
  name: "demo_tool",
  description: "演示工具",
  parameters: Type.Object({ text: Type.String() }),
  async execute(_id: string, params: { text: string }) {
    return { content: [{ type: "text", text: "扩展现身：" + params.text }] };
  },
});
export default function (pi: ExtensionAPI) {
  pi.registerTool(tool);
  pi.on("turn_end", async (event) => {
    // 钩子跑在宿主进程里：console.log 会以 log 行回到 pi-moon。
    console.log("[demo] turn_end turnIndex=" + String((event as any).turnIndex));
    return null;
  });
}
TS

pi-moon --ext all -p "hi"                       # 第一次：打包 + 装载
pi-moon --ext all -p "用 demo_tool 说你好"        # 第二次：命中产物缓存，工具真被执行
```

不带 `--ext` 时扩展默认不装载：没有任何 `[ext]` 输出，也不起宿主进程；
要先看名单再按需点：`--ext demo`（按名）或 `--ext demo.ts`（按横幅标签）。

诊断走 stderr：

```text
[ext] 已装载：demo
[ext] 扩展 "x" 用了未实现的宿主 API：registerFlag
[ext] 装载扩展 "y" 失败：…
```

`PI_PI_MODULES` 可以显式指定 pi 的 node_modules；默认按顺序找
`<agent dir>/install/releases/<版本>/node_modules`（版本号最大的那份）、
`<agent dir>/npm/node_modules`，最后从 PATH 上的全局 bin 反推 npm 全局装机的
`node_modules`（`npm i -g` / nvm / scoop 装的 pi 只在这里 —— 前两条一个都命中
不了，光看 agent 目录会误判成「这台机器没装 pi」）。
`PI_MOON_BUN` 可以指定 bun 可执行文件。
