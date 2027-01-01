# 工具：八个内置工具，开关与 pi 一致

`core/tools` 是工具注册表 + 执行器。它只依赖 `message` / `action`；「什么时候跑
工具」是 provider 的 effect 表决定的（`RunTools` → `@tools.execute`）。

```text
reducer ──► Cmd::RunTools(calls)
                │
                ▼
        provider 的 run_tools effect
                │  每个 call：
                │    dispatch ToolStart
                │    @tools.execute(state.cwd, call)   ← 读 / 写 / 跑命令
                │    dispatch ToolResult
                │  最后 dispatch ToolBatchDone
                ▼
        回到环上（step 收口，下一次 LLM 调用）
```

失败**不抛回环上**：每个调用都产生一条 `toolResult`（`is_error = true`），消息序列
保持合法，模型自己决定重试还是换办法。这与 pi 的 `runToolCall` 同口径。

扩展注册的工具（`pi.registerTool`）走**同一条 effect**：名字归扩展就交给扩展
宿主跑，内置工具照旧（见 [extensions](extensions.md)）。两者对中断、`ToolStart` /
`ToolResult` 的语义完全一致 —— 区别只在于扩展工具没有 `ToolProgress` 流。
扩展进程是否存在由 `--ext` 决定（默认不装载，见 [extensions](extensions.md)），
声明面由 `-t` / `-xt` / `--no-tools` 决定。

## 远程工具（RemoteReActAgent）

`--remote-tools <host:port>`（等价环境变量 `PI_MOON_REMOTE_TOOLS`）进入远程模式：
**事件环不动**，内置工具的定义与执行搬进一个独立的工具宿主进程（TCP 行协议，
协议形状与扩展宿主一致）。路由链是「扩展名册 → 远程名册 → 本地执行」—— 三个
执行位置共用同一条 effect，中断 / 进度 / 结果语义完全一致。

- **握手**：连接上的第一条消息是宿主的 `ready` 注册表（名字 / 描述 / 参数
  schema）；pi-moon 随后发 `hello` 把会话元数据（session id / provider /
  model）交给宿主注入工具环境变量。
- **开关与本地同口径**：`-t` / settings `defaultTools`（替换 / `+name` /
  `-name`）/ `--no-tools` / `--exclude-tools` / REPL `/tools <list>`（`none`
  全关）作用于**同一份选择规则**，只换声明来源 —— 本地查内置注册表，远程查
  宿主注册表（输出按注册表顺序、未知名字忽略）。`/tools` 换集走同一条
  `tools.changed`：下一次请求只带差额声明，执行侧立刻生效（未声明的名字硬调
  得「未知工具」）；会话落盘格式不变，恢复后声明状态接得上。
- **执行**：`{"op":"call"}` 一来一回，结果按 pi 形状折叠（与扩展工具共用同一份
  `outcome_of`）；无重连、无超时 —— 失败折成 `is_error` 的结果，环照常走。
  会话中途断线 / fatal 后，当前调用折错误、之后的调用**立刻**失败（不挂死、
  不重连），路由链其余部分（本地 / 扩展）照常；逐行诊断以 `[rtools]` 前缀进
  stderr（措辞带上宿主最近的噪音行）。远程工具不经 `execute_shell`：默认
  超时与耗时附注不生效，由远程宿主自己管。
- **启动**：连不上 / 握手失败直接退出（stderr `[rtools]` 前缀），不静默退回
  本地工具 —— 模型声明与真实可执行的必须一致。启动横幅出 `[Remote tools]`
  段：来源地址 + 当次生效的远程工具清单。
- **宿主部署**：常驻守护进程，bun 直接启动，不依赖 pi-moon 进程——

  ```bash
  bun core/rtools/host/tool_host.mjs --port 8787 --cwd <宿主工作区> \
    --modules <pi 的 node_modules>
  ```

  `--modules` 可用环境变量 `PI_PI_MODULES` 指定（pi-moon 侧与扩展宿主同一条
  解析逻辑：env 优先，再扫 pi 装机取版本号最大的那份，最后从 PATH 上的全局
  bin 反推 npm 全局装机的 `node_modules`）；手脚机器只需要 bun
  和 pi 装机，**不需要任何模型密钥**。v1 只绑 127.0.0.1；`--managed` 供
  pi-moon 拉起时使用（父进程关 stdin 宿主即退）。
- **信任边界（v1）**：明文 TCP，宿主默认只监听 localhost；跨机部署走 SSH 隧道
  或可信网络。

实现：`core/rtools`（客户端 + 宿主拉起层）、宿主脚本 `core/rtools/host/tool_host.mjs`
（经 `scripts/embed-host.mjs` 嵌进二进制，供测试与便利拉起）+ `core/sys` 的 TCP
传输；协议本体在 `core/rpc`。

## 工具清单

名字、描述、参数 schema 与 pi 的 `BUILTIN_TOOL_NAMES` 一致：

| 工具 | 默认（Windows） | 默认（其它平台） | 做什么 |
| --- | --- | --- | --- |
| `bash` | **开** | **开** | 跑 shell 命令（Git Bash / PATH 上的 bash；Unix 用 `/bin/bash` 或 `sh`） |
| `powershell` | **开** | 关 | 跑 PowerShell 命令（仅 Windows；`pwsh.exe` 优先） |
| `read` / `write` / `edit` / `grep` / `find` / `ls` | 关 | 关 | 内置实现仍在，但不再暴露给模型；读文件 / 搜内容都让模型走 bash |

默认开启集合随平台变化：**Windows 是 `bash` + `powershell`**（很多 Windows
机器没有 bash，只有 PowerShell），其它平台只有 `bash`。

**`settings.json` 里的 `defaultTools` 优先于平台默认**。配置根是 pi-moon
自己的 `~/.pi-moon/agent`（不读 pi 的 `~/.pi/agent`）；`defaultTools` 里非暴露面
的名字会被过滤（只留 shell）并在启动时 stderr 提示哪些被忽略了。要恢复
平台默认就删掉该项；显式点名用 CLI 的 `-t`（不经过滤，是逃生口）。

## 开关：与 pi 的 `resolveDefaultTools()` 逐条一致

配置在 pi-moon 自己的目录：`<agent dir>/settings.json`（默认 `~/.pi-moon/agent/settings.json`；`PI_MOON_AGENT_DIR` / `PI_CODING_AGENT_DIR` / `--agent-dir` 可覆盖）。

```json
{
  "defaultTools": ["bash", "powershell", "-powershell"],
  "shell": { "defaultTimeoutSeconds": 300 }
}
```

`shell.defaultTimeoutSeconds` 是 shell 工具的默认超时（秒）：不传 `timeout`
参数时按它限时；`0` = 关闭默认超时（不限时，旧行为）；最大 86400（24h）。
单次调用传合法 `timeout` 压过它；单次值非法仍是 `Invalid timeout` 错误，
不会静默回落。

解析规则（`core/tools` 的 `resolve_tool_selection`）：

1. 没配 / 空数组 → 平台默认（Windows：`["bash", "powershell"]`；其它：`["bash"]`）；
2. 出现**不带前缀**的名字 → 整份清单被**替换**（不是追加）；
3. 只有 `+name` / `-name` → 先取平台默认清单，再按顺序增删。

未知名字**不报错也不剔除**：与 pi 一样，结果是「那个工具不存在，于是没开成」
—— 它进不了发给模型的声明，也执行不了。

### CLI 覆盖

与 pi 的 `-t` / `-xt` / `--no-tools` 对齐：

```bash
# 替换整个选择（必须列全）
moon run cmd/pi-moon -- -t read,grep,ls -p "..."

# 从选择里去掉几个
moon run cmd/pi-moon -- -xt bash,powershell -p "..."

# 全关
moon run cmd/pi-moon -- --no-tools -p "..."

# 扩展：默认不装载；all 全量，名单按需（名字 = 文件去后缀 / 目录名 / 包名:相对路径）
moon run cmd/pi-moon -- --ext all -p "..."
moon run cmd/pi-moon -- --ext demo -p "..."
```

启动时的 stderr 会打出本次实际开着的工具：

```text
[workbuddy/cn:deepseek-v4.1-flash (thinking=high)]  tools=bash,powershell  ...
```

`prompt.tools` 轨迹节点也记着同一份清单（`count=5`）。

## 与 pi 的差异（有意保留）

| 差异 | 原因 |
| --- | --- |
| `edit` 只做**严格匹配** | pi 还有 NFKC / 智能引号 / 行尾空白的模糊匹配兜底。严格匹配更可预测，失败信息也照抄 pi。 |
| `find` 用 `rg --files` + 本地 glob 匹配器 | 不依赖 fd；`*` / `?` / `**` / `[...]` 都支持。没有 `rg` 时退回 `@sys.glob`（两端同一份实现，此时**不读** .gitignore）。 |
| `read` 的图片不做缩放 | pi 会把大图重新编码；这里原样转成 `data:` URL 发给模型。 |
| `ToolProgress` 的快照是**尾部截断后的全文** | 与 pi 的 accumulator 口径一致；超过 50KB 时早期内容会被裁掉。 |
| shell 结果**头尾截断**（与 pi 的差异） | pi 只留尾部；这里保留开头（启动信息）与末尾（报错），中间插入一行 `[... ]` 标记：省略行数 / 字节、完整输出文件路径、现成的 `grep` / `sed` 命令。格式只在 `core/tools` 的 `truncate_middle` 一处定义。 |

## 流式输出（ToolProgress）

shell 工具（`bash` / `powershell`）的 stdout / stderr **直写一个输出文件**
（`<OS 临时目录>/pi-moon-bash.<pid>.<rand>/output-<序号>.log`，每进程一目录）：

```text
spawn 进程（stdout / stderr → 同一个文件）
   │  轮询者每 100ms 读一次文件增量
   ▼
把「当前全文的尾部截断」交给 on_progress
   │
   ├─ provider: dispatch ToolProgress（state.tool_progress）
   └─ CLI: --show-tool-progress 时在 stderr 原地刷新最后一行
   ▼
shell 退出 → 再读一次增量 → ToolResult
```

- **调用返回时机 = shell 退出**，与管道 EOF 无关：`sleep 3 & echo started`
  立即返回；后台任务继承的是文件句柄，调用返回后继续往同一文件追加 ——
  永不 SIGPIPE、永不因管道满而阻塞。
- 输出**顺序**就是命令实际写的顺序（stdout / stderr 同一个 fd，与 pi 的
  merged 输出同形）。
- **输出文件去留**：结果被截断 → 文件留在盘上，标记里的路径指向它（措辞
  说明「至命令退出为止；之后的后台输出可能继续」）；超时有产出（partial
  非空）→ 同样保留 —— Unix 文案承诺后台任务仍在往这个文件写，删了承诺就
  不成立；其余未截断 → 收尾尽力删（Unix unlink；Windows delete-pending，
  失败就留着）。失控后台写端（如 `yes &`）会让文件无上界增长直到写端退出 ——
  与主流 shell 工具同，已接受。
- 默认超时 `shell.defaultTimeoutSeconds`（缺省 300s，`0` 关闭）：超时后保留已经
  产生的输出，并把「停了什么、后台任务的下场、怎么改」（附`pass "timeout"`
  与后台 / 加大超时两条出路）追加在 partial 输出后面；文案按平台说实话 ——
  Unix 只杀 shell 本体与前台子进程（后台任务存活），Windows 连后台一并停。
- 命令耗时 ≥ 30s 时结果末尾附 `[took Ns]`。
- 完整输出最多留 8MB（`max_stream_bytes`），模型看到的仍是头尾各一份（头 1/3、尾 2/3，50KB / 2000 行上限）。超过 8MB 时留存的是**前** 8MB，截断标记会注明「尾」止于第 8388608 字节。
- 进度不是状态：`ToolProgress` 只写 `state.tool_progress`，终值才进 `messages`。
- **后台服务的生命周期**：headless（`-p 'npm run dev &'`）跑完退出后服务存活，
  日志继续写进输出文件（子进程被 init 收养，pi-moon 退出不发它任何信号）；
  Web 服务进程退出同理。pi-moon 所在**终端**关闭时，SIGHUP 会打到同一会话的
  前台进程组，后台服务可能死 —— OS 语义，要活过终端请用 `nohup` / `setsid`
  （Windows：`Start-Process` 脱离控制台）。子进程继承 pi-moon 的 stdin，
  读 stdin 的后台服务会抢终端输入 —— 既有行为，不在本轮。
- 超时语义未变：取消任务组 → 库 graceful_cancel（SIGTERM → 5s → SIGKILL；
  Windows 杀整树）；partial 输出在同一文件里，截断时同样保留并指向它。

CLI 里可以直接看到：

```bash
moon run cmd/pi-moon -- -t bash --show-tool-progress \
  -p '用 bash 执行：for i in 1 2 3; do printf "step$i "; sleep 0.4; done'
```

stderr 会依次出现 `step1` / `step1 step2` / `step1 step2 step3`。

## 会话中途改工具集（`tools.changed`）

`state.prompt.tools` 是「当前可执行什么」，可以中途改：

```text
REPL：/tools read,bash
        │
        ▼
ToolsChanged([read, bash])
        │  只改 prompt.tools / tool_names
        │  finished 的 messages 一个字节不动
        ▼
下一次 AgentRun（请求即将发起）
        ├─ 与 prompt.declared_tools 做差
        ├─ 追加一条 system 消息（added / updated / removed）
        └─ declared_tools = 当前工具集（差额不会重发）
```

- `head_tools` 永远不动（装载时那一批）—— 前缀缓存靠它。
- 差额只作为**新消息**追加，不去改已有的 system prompt 或历史消息。
- 执行侧立刻生效（`prompt.tools` 同时是启用检查的来源）；模型侧从下一次请求起
  拿到新的 `tools` 字段 + 一条说明消息。
- 会话落盘会写一条 `tools.changed` 记录，恢复后当前工具集与声明状态都接得上
  （见 [session](session.md)）。

REPL 命令：

```text
/tools                 打印当前工具
/tools read,bash       换成这两个（未知名字会被忽略）
/tools none            全关
```

## 执行细节

```
@tools.execute(cwd, call : ToolCall) -> ToolOutcome
```

- `cwd` 来自 `state.cwd`；相对路径都按它解析（`~`、`@path`、`..` 会展开 / 折叠）。
- 参数是 `call.arguments`（JSON 文本）；坏 JSON / 缺参数 → 错误结果。
- **启用检查在执行侧也做一遍**：provider 把 `state.prompt.tools` 的名字传进
  `execute(enabled=...)`，所以没暴露的工具（比如非 Windows 平台的
  `powershell`）即使被模型硬调，也只会拿到「未知工具」—— 与 pi 的
  `getTool()` 同口径。
- 输出上限与 pi 一致的上限值：2000 行 / 50KB，但 shell 工具（bash /
  powershell）是**头尾截断**：保留开头与末尾，中间插入 `[... ]` 标记并给出完整输出的临时文件路径；read / grep / find / ls 仍是头部截断。
- 图片（jpg / png / gif / webp / bmp）读成两段内容：一段文本说明，一段
  `data:<mime>;base64,...` 的 image 块。
- shell 工具会拿到 `PI_SESSION_ID` / `PI_PROVIDER` / `PI_MODEL` /
  `PI_REASONING_LEVEL`（与 pi 同名），所以 system prompt 里的那条提示是真能用的。

## 测试

`core/tools/tools_wbtest.mbt` 覆盖：

- 默认集合、`+/−`、替换、重复、未知名字、CLI 剔除；
- 八个工具的定义与 schema（JSON 可解析）；
- glob 匹配器与头 / 尾截断；
- 一条完整链路：`write → read → edit → ls → grep → find → bash`（临时目录，
  跑完删除）；grep 的目录 / 单文件 / context、ls 的 dotfile、bash 的 `PI_*`
  环境变量都在里面；非零退出码 / 未知工具 / 坏参数 / 缺参数 / 未启用的工具
  都是错误结果；
- `edit` 保留 CRLF 与 BOM；`read` 把图片转成 text + `data:` image 块；
- shell 流式：`printf first; sleep 0.35; printf second` 的中间态确实在命令结束前
  到达；超时保留 partial 输出；
- `powershell`：Windows 上真跑，其它平台给明确错误。

`core/provider/provider_wbtest.mbt` 还钉了一条接线：`run_tools` 发给环上的
action 里，`ToolProgress` 出现在 `ToolStart` 与 `ToolResult` 之间。
