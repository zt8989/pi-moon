# pi-moon 迁移到 Go：方案调研

- 调研对象：zt8989/pi-moon，基线 `origin/master` = `2963739`（2027-01-01 19:59 +0800，`git fetch` 核实于 2027-01-02；本 worktree 分支 `zt8989/plan-go-migration` 已快进到同一 tip）。
- 查证日期：下文所有外部事实（stars、版本、license、API 支持）除另行注明外，均为 **2027-01-02** 用 `gh api repos/<owner>/<repo>`、`gh api repos/<owner>/<repo>/releases/latest` 与 `gh api -H 'Accept: application/vnd.github.raw' repos/<owner>/<repo>/contents/<path>` 直接读取；Go 版本来自 `https://go.dev/dl/?mode=json`，Go 发行说明来自 `https://go.dev/doc/go1.26`、`https://go.dev/doc/go1.27`。
- 性质：只读调研，不改代码。工作量档位口径（单人、熟悉本仓库）：S ≤ 3 人日；M ≈ 1–2 人周；L ≈ 3–4 人周；xL ≥ 2 人月。估算误差按 ±40% 看。

## 0. 结论先行

1. **现在不值得做「整体重写」，值得做的是「按层绞杀、从 provider 层开始」。** 全量忠实移植（含 1.8 万行测试语料）约 5–6.5 人月；只重建 provider 层约 1.5–2 人月，而这层恰好是 owner 点名的三件事（OpenAI 官方 Go SDK、Responses API、Anthropic 协议）收益最大、代价最小的地方。
2. **provider 层主轴：官方 SDK 双协议自组装 + 自家薄归一层。** openai-go v4.17.0 把 Responses API 当主 API（`client.Responses.New/NewStreaming`、`ResponseAccumulator`、服务端 compaction、Conversations、WebSocket 模式），anthropic-sdk-go v2.27.0 的 Messages 流式 / thinking 三态 / `output_config.effort` 与 pi-moon 现有 anthropic 线格式一一对应。网关与长尾 OpenAI 兼容供应商走自研轻量 HTTP+SSE（现有 MoonBit 实现直译）。zendev-sh/goai 是唯一能直接当 provider 基座的轻量库，建议作参考实现与测试对照，不作运行时依赖。
3. **MoonBit 侧的机会成本不是零。** `moonbitlang/async` 的 README 已写明「将被 `moonbitlang/core/async` 取代，新项目建议直接用后者」，且迁移指南列出的破坏性变更（TaskGroup 非泛型、`@io.Reader` 拆三、http server 回调签名改、process 重定向改枚举）正好打在 pi-moon 的 `core/sys`、`core/provider`、`cmd/pi-moon/webpage_*`、`core/ext`、`core/rtools` 上。继续投 MoonBit 意味着未来 2–4 人周的强制 IO 层迁移，加上 Responses API 要手写第五条线格式（2–3 人周）。
4. **改变结论的条件**（任一成立就把「按层绞杀」升级为「全面推进」）：(a) Responses API 成为 provider 主协议且需要服务端工具 / Conversations / WebSocket；(b) `moonbitlang/async` 停止维护或 `core/async` 迁移开始伤到 pi-moon；(c) Windows 进程树 / 控制台问题在 MoonBit 侧修不动。反向条件：如果 pi-moon 只打算服务 OpenAI 兼容网关 + Anthropic 两条线、且接受 `core/async` 迁移，那留在 MoonBit 更省。

## 1. 现状盘点

### 1.1 代码量（origin/master 2963739，按 `.mbt` 行数统计）

| 包 | 源码行 | 测试行 | 说明 |
| --- | ---: | ---: | --- |
| cmd/pi-moon | 4,859 | 2,581 | 另有生成物 `webpage_data.mbt` 3,820 行（嵌入的 chat-demo 页面），不计入 |
| core/session | 4,637 | 3,972 | JSONL、JSON Pointer、JSONPath、patch |
| core/provider | 4,595 | 3,812 | 双协议 + SSE + usage + effect 表 |
| core/loop | 2,614 | 1,822 | 迁移表 / 接线表 / safety |
| core/tools | 2,592 | 959 | 八个工具、截断、shell 流式 |
| core/ext | 2,406 | 1,026 | bun 宿主、发现、缓存键 |
| core/sys | 1,849 | 466 | native/js 两套平台层 + tty.c |
| core/context | 854 | 631 | AGENTS.md / SKILL.md |
| core/rtools | 860 | 1,255 | 远程工具 TCP 客户端 |
| core/trace | 666 | 189 | 轨迹树与渲染 |
| core/compact | 648 | 149 | 切点与摘要 |
| core/runtime | 346 | 892 | 驱动器 |
| core/action / state | 342 / 366 | 0 | Action 全集 / AgentState |
| core/message / common | 272 / 235 | 0 | 消息模型 / 枚举 |
| core/rpc / packages | 235 / 214 | 203 / 148 | 行协议 / 包解析 |
| cmd/main | 242 | 0 | 离线演示 |
| **合计** | **28,832** | **18,105** | |

非 MoonBit 资产：`web/chat-demo`（vendor 的 DeepSeek chat-demo，React 18 + rspack 2 + TypeScript，源码级补丁见 `PI_MOON_PATCHES.md`）、`core/ext/host/ext_host.mjs` 与 `core/rtools/host/tool_host.mjs`（bun 宿主脚本）、`scripts/*.mjs`（嵌入生成、mock 上游、用量对账）、`core/sys/tty.c`。

### 1.2 逐包能力清单与 Go 生态对应物

图例：✅ 有成熟组件可直接用；◐ 部分可用，需少量自写；❌ 无成熟对应物，需自写（一般是纯逻辑直译）。

| 包 | 现有能力（要点） | Go 生态有无成熟组件 | 对应物 / 备注 |
| --- | --- | --- | --- |
| core/common | `Phase`、`LlmErrorKind`、`StopCause/StopReason/TurnEndReason`、错误分类、文案 | ❌（也不需要） | Go 无 sum type，用 `interface{}` + 结构体变体直译 |
| core/message | `Message`/`Content`/`ToolCall`/`ToolResultPart`/`Usage`（五分栏 + cost） | ✅ | `encoding/json`；Go 1.27 新增 `encoding/json/v2` + `jsontext`（来源：go.dev/doc/go1.27，2027-01-02），对「严格解码 / 未知字段 / 精确数字」更友好 |
| core/action | 34 个 `AgentAction` 变体 + 载荷 | ❌ | 直译；`Cmd` 是数据，Go 里用 `interface` + 类型开关 |
| core/state | `AgentState`（60 余字段）、`InitialStateOptions` | ❌ | 直译 |
| core/loop | `transition`/`wiring`/`reduce`、重试判定、队列投递、`decide_compaction`、`async_safety_violations`、`state_fingerprint`（穷举器用） | ❌ | Go 生态没有采用度高的 Elm/redux-loop 库；reducer 是纯函数，直译即可 |
| core/runtime | `Agent` 驱动器：即时归约 + 延迟 effect 队列、`EffectTable`、`Dispatch`、`EventSink`、防死循环 budget | ◐ | 需自写**单 goroutine 事件循环**保证 reducer 无竞态（见 §3.1）；`golang.org/x/sync/errgroup`（golang/sync 942★，BSD-3，推送 2026-11-09）可作辅助但语义不同（抢占式） |
| core/compact | token 估算、切点（不切 toolResult、turn-prefix）、摘要消息、阈值夹紧 | ❌ | 直译（算法照 pi，自写是刻意的） |
| core/trace | 树、tip 规则、`render_tree`（lazygit 风格） | ◐ | 直译；截断当前按 UTF-16 长度，若要显示宽度用 mattn/go-runewidth |
| core/context | AGENTS.md 一族发现、SKILL.md 注册表（多根 + 包）、prompt 模板、`/skill:` 展开、内置技能物化 | ✅ | `os`、`path/filepath`、`strings`；无需库 |
| core/provider | pi 形状配置（models/auth/settings，三种旧形状）、`Protocol` 两线格式、请求体 + compat 表（thinking 六种格式、maxTokensField、reasoning_content 回传等）、SSE 解析（单行 data）、`StreamAccumulator`（tool_calls 按 index 拼）、usage 五分栏 + 成本、错误分类、idle「无模型事件」语义、`ProviderHooks`、外部 / 远程工具路由 | ✅（主轴）/ ◐ | openai-go v4（Responses + Chat Completions）、anthropic-sdk-go v2（Messages）、自研轻量 HTTP+SSE（网关）；详见 §2.1 |
| core/tools | 八个工具定义 / 执行、`resolve_tool_selection`、glob 匹配（`*` `?` `**` `[...]`）、头/尾/中截断、`execute_shell`（stdout+stderr 直写同一文件、`TailReader` 每 100ms 增量、超时保留 partial、中断 watcher 杀进程、8MB 上限） | ✅ | `os/exec`（`*os.File` 重定向 = fd 直传，`Cancel`+`WaitDelay` = SIGTERM→SIGKILL）；`bmatcuk/doublestar` v4.10.9（734★，MIT）替自写 glob；Windows 进程树用 Job Object（§2.6） |
| core/sys | fs / 子进程 / 标准流 / 终端四件套各两份实现（native ↔ js），`spawn_session`（常驻宿主）、`spawn_to_file`、`run_capture`、`TailReader`、`TcpConn`、`tty.c`（VT 输出开关 + 代码页切 65001） | ✅ | `os`、`os/exec`、`net`、`golang.org/x/sys/windows`（`SetConsoleMode`、`SetConsoleOutputCP`）、`golang.org/x/term`（golang/term 314★，BSD-3）；**js 后端在 Go 里没有对应物**（§3.6） |
| core/session | 单文件 JSONL（header / model.init / message / compact / prompt.init / tools.changed / add / close / project）、append-only writer、回放、`session get`（transcript + ref + `--jsonpath`）、`session patch`（投影 + 先验证后落盘 + 字段级 JSON Pointer）、cwd 编码、UUIDv7 文件名、按 id 解析 | ✅ / ◐ | `bufio` + `encoding/json`；UUIDv7：google/uuid v1.6.0（6,171★，BSD-3）有 `NewV7`；JSON Pointer（RFC 6901）直译；JSONPath 子集可直译或用 ohler55/ojg v1.28.10（959★，MIT，支持过滤器）；`evanphx/json-patch` v4.13.0（1,232★，BSD-3）是 RFC 6902 语义，与 pi-moon 的「append-only 投影」语义不同，不适用 |
| core/ext | 发现（agent dir / `.pi/extensions` / 包声明）、FNV-1a64 缓存键、bun 定位（Windows `.cmd` 垫片坑）、宿主脚本嵌入、`--ext` 选择、常驻宿主 `ExtRuntime`（call / emit）、pi node_modules 解析 | ✅ | `os/exec` + `bufio` + `hash/fnv` + `embed`；行协议本体在 `core/rpc`；宿主逻辑在 `.mjs` 不变 |
| core/rpc | `Duplex`（字节双工）+ `Session`（跨块攒行、log 噪音、一次一条在途、id 自检、fatal） | ❌（不需要） | 直译；`net/rpc/jsonrpc` 语义不符 |
| core/rtools | `RemoteTools::connect`（TCP + hello 握手）、`ToolHostProcess`（`--managed` 拉起） | ✅ | `net.Dial` + rpc 直译；宿主脚本不变 |
| core/packages | settings `packages` → 扩展 / 技能 / 提示模板 | ✅ | `encoding/json` + `filepath` |
| cmd/pi-moon · main.mbt | CLI 参数解析（`CliError`）、`--list-models`、`-p` headless、会话 `-s/-c`、`session get/patch` 子命令、启动横幅、`--ext`/`--remote-tools`/`--show-*` | ✅ | 标准库 `flag` 不够（要 `-t a,b`、`--flag=val` 混排），可直译现有解析器或用 `alecthomas/kong` v3（3,225★，MIT）/ `spf13/cobra`（45,000★，Apache-2.0） |
| cmd/pi-moon · webpage_server.mbt | `@http.Server` 单线程事件循环 + 任务组；路由表 10 条；端口 8787 起顺移 20 个；janitor 每 400ms 落盘 / 裁剪日志 | ✅ | `net/http`（Go 1.22 起带方法 + 通配路由，`mux.HandleFunc("POST /anthropic/v1/messages", …)`）；需要中间件再上 go-chi/chi v5.5.0（23,356★，MIT）；框架（gin 89,916★ / echo 32,932★ / fiber 41,265★）对这个规模是多余的 |
| cmd/pi-moon · webpage_bridge.mbt | `GET /models`、附件 multipart 上传 / 删除（手写 boundary 解析）、错误信封 | ✅ | `mime/multipart` 标准库替手写解析 |
| cmd/pi-moon · webpage_stream.mbt | 内核 action → Anthropic SSE 帧的状态机（`message_start` 带真实模型、`pi_tool` 自定义块、60ms 轮询、15s `: keepalive`） | ◐ | 出站 SSE 用 `http.Flusher` 手写帧（要和页面逐字节兼容，含自定义块，不能用 SDK 类型）；入站 SSE 由 SDK 承担 |
| cmd/pi-moon · webpage_session.mbt | `KernelSession` 注册表、`x-pi-moon-session` 绑定、`web-bindings.jsonl` 索引与墓碑、同会话排队（3 分钟）、unattended 标记、`/api/abort` 定向中断 | ◐ | 直译；并发用 `sync.Mutex` 替 `@async.Mutex` |
| cmd/pi-moon · webpage.mbt + webpage_data.mbt | 静态文件服务（严格 CSP、immutable 缓存）+ 生成物嵌入 | ✅ | `//go:embed` + `embed.FS` 替掉 3,820 行生成物与 `scripts/embed-chatpage.mjs` |
| web/chat-demo | React 18 + rspack 2.0.2 + TS 7.0.2；12 条源码补丁；产物 `dist/` 嵌入二进制 | — | **不受迁移影响**：只依赖同源 HTTP 路由与 Anthropic 协议帧（§5.5） |
| scripts | `embed-chatpage.mjs`、`embed-host.mjs`、`mock-anthropic-messages.mjs`、`reconcile-usage.mjs`、`moon.sh`、`cc-glibc231/*` | ✅ | 两个 embed 脚本由 `go:embed` 取代；mock 上游可保留（node）或改 `httptest.Server`；`reconcile-usage.mjs` 保留；`moon.sh` 与 glibc 包装 cc 删除 |

### 1.3 盘点中发现的三处事实修正（影响差距清单）

1. **TUI 已经不存在。** commit `013837f`（"async-safety kernel hardening + machine verification; TUI → Web UI"）删除了 `cmd/pi-moon/tui*.mbt`，`webpage_server.mbt` 首注释写明「TUI 已移除」。因此任务里列的 **ReadConsoleInputW / raw mode** 一类细节在当前代码里没有；README 中「终端界面已经按这个形状接上了」「vendor/tui submodule」是过期文字，`moon.work` 只含 `"."`，`vendor/tui` 目录未检出。
2. **没有 CJK 宽度处理，也没有 diff 渲染。** `core/trace/trace.mbt` 的 `truncate` 按 `text.length()`（UTF-16 单元）截断；`webpage_stream.mbt` 的摘录按字符迭代不劈代理对；仓库里没有 wcwidth / East Asian Width / unified diff 代码（`rg` 排除嵌入页面后零命中）。这两项是「迁 Go 后如果要补，Go 有现成件」（§2.5、§3.3），不是「迁移会丢的能力」。
3. **`redirect_to_file` 类 fd 重定向确实在用，而且 Go 的对应物更直接。** `core/sys/proc_native.mbt` 的 `spawn_to_file` 调 `@process.redirect_to_file`，`core/tools/exec.mbt` 用 `TailReader` 轮询增量；Go 里 `cmd.Stdout = f`（`*os.File`）就是 fd 直传、无拷贝 goroutine，`cmd.Stderr = cmd.Stdout` 共用同一 fd 保持顺序，`f.ReadAt(off)` 做尾读。一一对应。

## 2. 成熟组件调研

### 2.1 LLM 侧

#### 2.1.1 openai/openai-go（官方）

- 仓库与维护：`openai/openai-go`，3,584★，Apache-2.0，未归档，最近推送 2027-01-01，最新 **v4.17.0（2026-12-30）**。README 明言「Pull requests are limited to repository collaborators」，即只接受官方更新；anthropic-sdk-go 同为生成式 SDK（仓库含 `.stats.yml`），两家都随上游 API 自动更新。
- **Go 版本要求（README「Requirements」）：v4 要求 Go 1.26+**（并要求 1.26.9 / 1.27.2 以上补丁以获得 HTTP/2 安全修复）；Go 1.25 需钉 v3.74.0（无保证的修复与安全回移）；Go 1.22–1.24 钉 v3.44.0。本机是 go1.25.7；go.dev 当前稳定版 go1.27.5 / go1.26.12。
- **Responses API：一等公民。** README 首句「The primary API … is the Responses API」。关键 API 面（README + `responses/api.md`）：`client.Responses.New(ctx, responses.ResponseNewParams{Model, Input, Instructions?, Tools?, PreviousResponseID?, Conversation?, Store?, MaxOutputTokens?, Reasoning?, Text.Format?, ContextManagement?…})`；`client.Responses.NewStreaming(ctx, params)` 返回 `*ssestream.Stream[ResponseStreamEventUnion]`（`Next()/Current()/Err()/Close()`）；事件类型含 `ResponseTextDeltaEvent`、`ResponseFunctionCallArgumentsDeltaEvent/DoneEvent`、`ResponseOutputItemAddedEvent`、`ResponseCompletedEvent/FailedEvent/IncompleteEvent`、`ResponseReasoningItem`、`ResponseUsage`；`responses.ResponseAccumulator` 做增量文本 / 工具入参快照；`client.Responses.Compact` 与 `ContextManagement{Type:"compaction", CompactThreshold}` 服务端压缩；`client.Conversations.*`；`client.Responses.Connect`（WebSocket 模式，lanes、`StreamID`、60 分钟连接寿命）；`client.Realtime.Connect`、`client.Live.Connect`。
- **Chat Completions：仍在**（`# Chat` 服务、`shared.ChatModel`、`shared.ReasoningEffort`），但 README 把它放在 Responses 之后；`docs/MIGRATION_4.0.0.md` 末节是「Retired Chat Completions models」。
- **工具**：`responses.FunctionToolParam`（自定义函数）、`ResponseFunctionWebSearchParam`、`FunctionShellTool`、文件检索 / 向量库 / 图像生成 / MCP / computer use 等内置工具；输出项 `function_call`（`CallID`、`Arguments`）与输入项 `ResponseInputItemFunctionCallOutputParam` 回传结果。
- **与 pi-moon 直接相关的三条行为约束**：
  1. **v4 强制 HTTPS**：`MIGRATION_4.0.0.md`「Authenticated HTTP」——「Authenticated OpenAI requests now require HTTPS. Replace remote `http://` base URLs with `https://`; remote plaintext requests fail before credentials are attached」。只有 localhost / 环回 IP 可用 `option.WithUnsafeAllowHTTP()`。pi-moon 现在的用法是 `http://gw:7863/v1` 这类局域网明文网关——在 v4 下要么网关上 HTTPS，要么钉 v3.74.0，要么网关走自研轻量客户端。
  2. **内置重试默认 2 次**（408/409/429/5xx/连接错误，指数退避 + `Retry-After`）；pi-moon 的重试由 reducer 掌管，必须 `option.WithMaxRetries(0)` 关掉。
  3. **请求默认不超时**，靠 context；pi-moon 的「无模型事件 idle」语义需要在外层自己计时（`ssestream` 逐事件 `Next()`，可在事件边界检查空闲）。
- 其它：`option.WithBaseURL`、`WithHeader`、`WithHTTPClient`、`WithMiddleware`、`WithResponseInto(&httpResp)`（拿响应头）、`SetExtraFields`（发未文档化字段，网关 compat 要用）；错误是 `*openai.Error`（`StatusCode`、请求 / 响应、错误体 JSON），能读 `error.message` 原文（pi-moon 的 overflow 判定靠 "prompt is too long" 文案）。

#### 2.1.2 anthropics/anthropic-sdk-go（官方）

- 仓库与维护：`anthropics/anthropic-sdk-go`，1,286★，**Apache-2.0**（README：v2 起从 MIT 改为 Apache-2.0，旧版本与历史贡献仍是 MIT），最近推送 2026-12-22，最新 **v2.27.0（2026-12-22）**；Go 1.25+。
- API 面（`message.go`，gh api 读取）：`client.Messages.New(ctx, MessageNewParams)`、`client.Messages.NewStreaming(ctx, params) (*ssestream.Stream[MessageStreamEventUnion])`、`client.Messages.CountTokens`。`MessageNewParams` 字段：`MaxTokens`（必填）、`Messages []MessageParam`、`Model`、`System []TextBlockParam`、`Thinking ThinkingConfigParamUnion`（`ThinkingConfigParamOfEnabled(budgetTokens)`、adaptive、`NewThinkingConfigBetweenToolsParam()`、`NewThinkingConfigDisabledParam()`）、`OutputConfig.Effort`（low/medium/high/xhigh/max）、`CacheControl`、`Tools []ToolUnionParam`、`ToolChoice`、`StopSequences`、`Metadata`、`ServiceTier`、`Speed`、`Container`；辅助构造 `NewUserMessage`、`NewTextBlock`、`NewImageBlockBase64`、`NewToolResultBlock(toolUseID, content, isError)`、`NewServerToolUseBlock`。
- 这与 pi-moon `anthropic_request.mbt` 的请求体 `{model, max_tokens, messages, system, stream, tools, thinking, output_config, temperature}` 和两套 thinking（预算表 minimal 1024 / low 2048 / medium 8192 / high·xhigh·max 16384；adaptive + effort）**形状一致**；`option.WithBaseURL`/`WithHTTPClient` 存在，`option/requestoption.go` 里没有 HTTPS 强制（只有默认 base URL 常量）。
- 附带：`toolrunner` 包（`tools.md`：「automatically running the conversation loop between Claude and your tools until Claude produces a final response」，`NewBetaToolFromJSONSchema` 等）——pi-moon 不需要它掌管循环，只借用其参数校验思路即可；仓库还含 `mcp/`、`skill.go`、beta 的 `betasession*` / `messagethread*`（会话 / 线程的 beta 面，未核其 GA 状态）。

#### 2.1.3 非官方 / 社区 SDK 与「Vercel AI SDK Go 对标」轻量库（owner 清单二，逐个实证）

| 项目 | 实证结果（2027-01-02） | Responses API | Anthropic | 对 pi-moon provider 层的定位 |
| --- | --- | --- | --- | --- |
| **zendev-sh/goai** | 真实。255★，MIT，v0.11.0（2026-10-31），推送 2026-11-28，`go 1.25.0`。不依赖官方 SDK，`provider/` 下 33 个目录全部自带 HTTP。README 证实 GenerateText/StreamText/GenerateObject/StreamObject/Embed/GenerateImage、WithMaxSteps（默认 1 = 不循环）、MCP、25+ 提供商（repo 描述写 21+） | 有：`provider/openai/responses.go` + `responses_stream.go`；Responses 流默认 5 分钟 provider 事件空闲超时（`WithResponsesStreamIdleTimeout`） | 有，原生：thinking `enabled+budgetTokens` / `adaptive` / `disabled`、`effort→output_config.effort`、`cache_control`、`cache_read_input_tokens` / `cache_creation_input_tokens` 解析、`redacted_thinking` 捕获、`interleaved-thinking-2025-05-14` beta | **可作基座**。`WithBaseURL/WithHeaders/WithHTTPClient`（anthropic 另有 `WithURLBuilder/WithBodyTransformer`）能接 magpie 式网关；`WithMaxRetries` 默认 2 可设 0；`APIError{StatusCode, Message, IsRetryable, ResponseBody}`；`provider.Usage{InputTokens, OutputTokens, TotalTokens, ReasoningTokens, CacheReadTokens, CacheWriteTokens}` 与 pi-moon `TokenUsage` 一一对应。风险：单项目、255★、空闲语义固定口径 |
| azrtydxb/go-ai-sdk | 真实。2★，Apache-2.0，v0.11.0，推送 2026-12-07，`go 1.26`；README 称 40 提供商（清单说 39）、iter.Seq | README 无 | 有（10 处提及） | 采用度极低，不作基座 |
| reboxjs/go-ai | 真实但是 **fork**：0★，Apache-2.0，parent = digitallysavvy/go-ai，最后推送 2026-04-27（停滞） | — | — | 剔除 |
| digitallysavvy/go-ai（上游） | 真实。53★，Apache-2.0，v0.5.4，推送 2027-01-02，`go 1.26`；README 有 useChat、1 处 Responses API | 有提及 | 有 | 小项目，不作基座 |
| **grafana/ai-sdk**（Grafana AI SDK for Go） | **真实，Grafana Labs 官方 org**。268★，Apache-2.0（仓库内 `ai-gateway/` 模块为 AGPL-3.0），**v0.1.0-alpha.5（2026-10-28）**，`go.mod` 要求 **go 1.27.3**；providers：anthropic / openai / openai-compatible / azure / bedrock / grafana | 无 | 有 | README 明言与 Vercel `@ai-sdk/react` **线协议兼容**（`useChat/useCompletion/useObject`，`WriteUIMessageStream`），对「换 Vercel 风格前端」有参考价值；alpha + 无 Responses + 工具链过高，不作基座 |
| omnillm/omnillm | 真实但**不是库**：4★，MIT，v0.0.4，`go 1.27`，依赖 openai-go/v3 v3.35.0；自述「Unified LLM gateway and control plane」（CIF 归一化、failover、web 控制台） | 网关侧有 | 网关侧有 | 定位不符，剔除 |
| sashabaranov/go-openai | 真实。10,815★，Apache-2.0，v1.44.0（2026-11-23），非官方；代码搜索 `"/v1/responses"` 命中 3 处 | 部分 | 无 | 社区最流行的非官方 OpenAI 库；有官方 SDK 后不必选它 |

清单二 5 项全部真实存在、无幻觉；其中 2 项（reboxjs/go-ai、omnillm）不适合当基座。

#### 2.1.4 完整 agent 框架（owner 清单一，只记存在性）

owner 明确「完整 agent 引入代价太大」。下表只做实证与一行记录，**全部不作为基座候选，其组件设计可个别借鉴**。

| 项目 | 实证结果（2027-01-02） | Responses / Anthropic |
| --- | --- | --- |
| go-magic | 真实：magicwubiao/go-magic，37★，MIT，推送 2027-01-01，v0.5.9；22+ 提供商、BubbleTea TUI、Vue3 面板属实 | README 的 Responses 只是「streaming responses」，**无 Responses API**；有 Anthropic |
| Seshat（Claude Code Go 替代品） | **疑似幻觉**：`seshat in:name language:go` 只命中无关小项目（最大 12★ 是 Postgres TUI）；无匹配仓库 | — |
| goclaw | 真实：nextlevelbuilder/goclaw，3,751★，推送 2026-12-26；**CC BY-NC 4.0（非商用）** | 无 Responses；Anthropic 原生 HTTP+SSE；清单的「8 阶段流水线」与 README（5-layer）不符 |
| tRPC-Agent-Go | 真实：trpc-group/trpc-agent-go，2,006★，Apache-2.0，推送 2027-01-01，v1.13.0；OpenTelemetry / GraphAgent / Prompt Caching 属实 | **有**（`model/openai/sdkv3/responses/`，基于 openai-go v3）；有 `model/anthropic` |
| Eino | 真实：cloudwego/eino 13,981★ Apache-2.0 v0.9.24；eino-ext 851★ | **有**：`eino-ext/components/model/agenticopenai` 同时提供 Chat Completions 与 Responses；有 claude model |
| Phero | 真实：henomis/phero，80★，Apache-2.0，推送 2026-12-31；handoffs / A2A / MCP / RAG 属实 | 无；有 Anthropic |
| agent-go（liliang-cn） | 真实：11★，MIT，模块 v3，推送 2026-12-22；agent loop 库（无 CLI/UI） | 未核 |
| agno-golang | 真实但**非官方**：devalexandre/agno-golang，30★，MIT，推送 2026-12-30（Agno 官方是 Python）；另 rexleimo/hno 69★ 自称 Agno-Go | 未核 |
| langchaingo | 真实：tmc/langchaingo，9,836★，MIT，v0.1.22（2026-12-30） | 未核 |
| Protocol-Lattice/go-agent | 真实：264★，Apache-2.0，推送 2026-09-30；Guardrails / Checkpoint / UTCP 属实 | 未核 |
| Blades | 真实：go-kratos/blades，827★，MIT，推送 2026-12-25；事件驱动多模态 Agent 框架 | 无；有 Anthropic |
| AgentScope.Go | 真实：agentscope-ai/agentscope-go（阿里 AgentScope 官方 org），99★，Apache-2.0，推送 2026-12-31 | **有**：README 证实 OpenAI（Chat Completions 与 Responses）、Anthropic、ReAct、MCP |

12 项里 11 项真实、1 项（Seshat）疑似幻觉；真实项目里只有 tRPC-Agent-Go、Eino、AgentScope.Go 三家实现了 Responses API，且都是完整框架。

#### 2.1.5 官方 SDK 自组装 vs 统一库：结论

pi-moon 是 agent 内核，不是框架应用；provider 层要的是「线格式 + SSE + usage + 错误分类」四件事，循环 / 重试 / 中断都在 reducer 与 effect 表里。因此：

- **官方 SDK 双协议自组装**（推荐主轴）：类型最全、Responses 新特性第一时间可用、Anthropic thinking 三态与 pi-moon 现状一一对应；代价是 Go 工具链升到 1.26+、两套类型体系要自己做归一层（`StreamAccumulator` 的输入改成「协议无关事件」）、openai-go v4 的 HTTPS 强制要绕（网关走自研轻量客户端或钉 v3.74.0）。
- **zendev-sh/goai 统一库**：覆盖度最高、六字段 usage 对得上、可关重试；但它是 255★ 的单项目依赖，空闲超时是固定口径，DeepSeek `reasoning_content` / Qwen `enable_thinking` 这类 compat 细节要看它的 `openaicompat` codec 是否覆盖。作参考实现与测试对照（尤其它的 Responses 空闲超时与 tool-call 分片处理），不作运行时依赖；若 owner 接受单项目依赖，它可以直接顶替基座。
- **完整框架**（Eino / tRPC-Agent-Go / AgentScope.Go / Blades / Phero 等）：引入即把 reducer 的所有权交出去，与 pi-moon「Cmd 是数据、reducer 是纯函数、重试在 reducer」的核心设计冲突，不选。

### 2.2 传输：SSE 客户端 / 服务端、长连接

| 需求 | 组件 | 实证 | 判断 |
| --- | --- | --- | --- |
| 入站 SSE（LLM 流） | openai-go / anthropic-sdk-go 内置 `packages/ssestream`（`Stream[T].Next()`） | 两 SDK 的 `NewStreaming` 均返回 `*ssestream.Stream[…]`（§2.1.1、§2.1.2） | 优先用 SDK 的；自研网关客户端用 `bufio.Reader` 按行解析（pi-moon 现有口径：单行 data，`event:` 行可省） |
| 独立 SSE 库 | tmaxmax/go-sse v0.12.0，534★，MIT，推送 2026-11-06；README 自述「fully spec-compliant HTML5 server-sent events」，有「how do I read my LLM's response」一节，含客户端与服务器 | r3labs/sse 1,052★ 但 MPL-2.0 且最后推送 2024-06（停更），不选 | 需要多行 data / 自动重连时用它；pi-moon 的出站桥要发 `pi_tool` 自定义块与 `: keepalive`，手写更可控 |
| 出站 SSE（Web 桥） | `net/http` + `http.Flusher`（标准库） | — | 直译现有帧状态机；`http.NewResponseController` 统一控制 Flush / 超时 |
| WebSocket / 长连接 | gorilla/websocket 24,885★ BSD-2（最后推送 2025-03）；coder/websocket 5,645★ ISC 推送 2026-12-22；openai-go v4 自带 Responses WebSocket 模式（`client.Responses.Connect`） | Go 1.26 / 1.27 发行说明里 `net/http` 没有 WebSocket（2027-01-02 查 go.dev/doc/go1.26、go1.27） | pi-moon 当前不需要 WebSocket（页面用 SSE，LLM 用 SSE）；只在要用 Responses WebSocket 模式省 TTFT 时才引入 |
| TCP 行协议（rtools） | `net` 标准库 | — | 直译 |

### 2.3 会话存储（JSONL）

- **JSONL 读写**：`bufio`（`Scanner` 需放大缓冲或自写按行读）+ `encoding/json`；Go 1.27 的 `encoding/json/v2`（`UnmarshalDecode` 带 `Options`，未知字段 / 重复键 / 数字精度可控）适合 pi-moon 的「严格解码 + 前向兼容」双口径（来源：go.dev/doc/go1.27，2027-01-02）。
- **UUIDv7**：google/uuid v1.6.0（2024-01-23；6,171★，BSD-3）含 `NewV7`（代码搜索命中）。注意其仓库 2024-11 后无推送，但它是事实标准。
- **JSON Pointer（RFC 6901）**：pi-moon 的 `pointer.mbt` 三语义（replace / delete / insert_after）是自定义扩展，直译（RFC 本身极小）。
- **JSONPath 子集**：ohler55/ojg v1.28.10（959★，MIT，推送 2027-01-01）是 Go 里最完整的 JSONPath（含过滤器）；pi-moon 只需 `$` 可省、`.name`、`[n]`/切片、`[*]`、并集、`[?(@.k==v)]`，直译约 420 行更可控（规划附录 A 文法是唯一权威）。PaesslerAG/jsonpath（220★，BSD-3）2019 年后无 release，不选。
- **JSON Patch**：evanphx/json-patch v4.13.0（1,232★，BSD-3）是 RFC 6902 的「就地打补丁」语义；pi-moon 的 `session patch` 是 **append-only 投影**（历史行永不改写，回放时叠加），语义不同，不用它。
- **sjson/gjson**（tidwall，2,744★ / 15,566★，MIT）：字段级寻址时若想免掉反序列化整条消息可以借鉴，但 pi-moon 的校验要求「改写后整条消息必须能严格解码」，整条解码反而更安全。

### 2.4 Web UI 后端

- **`net/http` 足够**：Go 1.22 起 `http.ServeMux` 支持「方法 + 路径模式」（`"POST /anthropic/v1/messages"`、`"DELETE /api/sessions/{id}"`），pi-moon 的 10 条路由不需要框架。
- 可选中间件路由：go-chi/chi v5.5.0（23,356★，MIT，2026-10-14）；gin / echo / fiber 对这个规模是过度设计，且 fiber 基于 fasthttp（与 SDK 的 `net/http` 客户端生态割裂）。
- **嵌入页面**：`//go:embed web/chat-demo/dist` + `embed.FS`，`http.FileServer` + 手写 CSP 头；替掉 3,820 行生成物与 `scripts/embed-chatpage.mjs`，同步测试改成「embed 与 dist 逐文件哈希一致」。
- **multipart 上传**：`mime/multipart`（`r.ParseMultipartForm`、`FormFile("file")`）替 `webpage_bridge.mbt` 的手写 boundary 解析。
- **会话注册表**：`sync.Mutex` + map；400ms janitor 用 `time.Ticker` + 单 goroutine。

### 2.5 TUI（若未来复活）

pi-moon 当前无 TUI；若复活，Go 有最成熟的一套：charmbracelet/bubbletea v2.5.0（46,399★，MIT，2027-01-01）、lipgloss v2.1.2（12,194★，MIT）、gdamore/tcell v3.6.0（5,253★，Apache-2.0）、charmbracelet/x（348★，MIT：`ansi`、`cellbuf`、`input`、`term`、`wcwidth`、`windows`、`conpty`、`xpty` 等子包，Windows 控制台输入事件处理在这里）。显示宽度：mattn/go-runewidth v0.0.34（734★，MIT，East Asian Width）+ rivo/uniseg v0.3.0（752★，MIT，字素簇；2022 年后无新 tag 但 2026 年仍有提交）。这正是 MoonBit 侧当年要 fork `tui.mbt` 加 true-color 的那块——Go 不需要 fork。

### 2.6 工具执行：os/exec + 进程组 / 超时 / 管道

| pi-moon 现状 | Go 对应 | 说明 |
| --- | --- | --- |
| `spawn_to_file`：stdout/stderr 直写同一文件，返回时机 = shell 退出（与管道 EOF 无关），后台任务继续写同一文件 | `cmd.Stdout = f; cmd.Stderr = cmd.Stdout`（`f` 为 `*os.File`） | os/exec 文档：`*os.File` 直接把子进程 fd 连到文件，不经拷贝 goroutine；同一 fd 保证 stdout/stderr 顺序 |
| `TailReader` 每 100ms 读增量 | `f.ReadAt(buf, off)` + `time.Ticker` | 直译 |
| 超时：取消任务组 → 库 graceful_cancel（SIGTERM → 5s → SIGKILL；Windows 杀整树） | `cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }` + `cmd.WaitDelay = 5 * time.Second`（Go 1.20 引入）；或 `context.WithTimeout` + `exec.CommandContext` | `CommandContext` 的 Kill 是 SIGKILL，要「先 TERM 再 KILL」必须用 `Cancel` + `WaitDelay`；Windows 上 `Signal` 不可靠，用 Job Object 或 `taskkill /T /F` |
| Windows 杀整树 | `golang.org/x/sys/windows` 的 `CreateJobObject` / `AssignProcessToJobObject` / `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`（代码搜索命中该常量）；Go issue #79927「os/exec: allow on windows to add a JOB_OBJECT on process creation」已于 2026-11-23 关闭 | 没有事实标准的库，公认做法是约 40 行自己写（molon 的 gist、v0lka/fl1nt/sysproc 的 `AssignKillOnCloseJob` 都是这个模式） |
| 后台服务存活（`npm run dev &` 跑完退出后服务存活，子进程被 init 收养） | 不挂 Job Object、不设 `Cancel`、stdin 用 `Empty`（`cmd.Stdin = nil` 即继承空）即可；要活过终端用 `CREATE_NEW_PROCESS_GROUP`/`DETACHED_PROCESS` | 与 pi-moon「Windows 用 Start-Process 脱离控制台」的既有文案一致 |
| `spawn_session`（常驻宿主，活过任务组） | `exec.Command` 不带 context 即可；关闭走 `stdin.Close()` 让宿主自己退 | 与 pi-moon 现在的口径相同 |
| bun 定位的 Windows `.cmd` 垫片坑 | Go `exec.LookPath` 在 Windows 按 PATHEXT 找扩展名（`os/exec/lp_windows.go`），`syscall.StartProcess` 对 `.bat/.cmd` 有专门分支（`exec_windows.go` 的 `hasBatchExtension`）；参数转义仍是开放问题（Go issue #69939） | 比 MoonBit 侧「CreateProcess 不认 PATHEXT」好得多，但 pi-moon 现有「找到 `.cmd` 旁边的真 exe」策略仍应保留 |
| PTY（当前不需要） | creack/pty v1.1.25（2,136★，MIT，2026-12-31）；charmbracelet/x/conpty | 备而不用 |
| 进程树枚举（备选） | shirou/gopsutil（11,950★，license NOASSERTION——仓库含 BSD-3 与 Apache-2.0 混合，需自查） | `process.Children()` + `Kill()` 可做跨平台树杀，但 Job Object 更可靠 |

### 2.7 扩展生态备选：MCP

modelcontextprotocol/go-sdk v1.9.1（2026-12-07；5,539★；LICENSE 处于 MIT → Apache-2.0 过渡期，新代码 Apache-2.0）。pi-moon 的扩展走 bun 宿主行协议，与 MCP 无关；但若未来把「远程工具宿主」或「内置工具」对外以 MCP 暴露，官方 Go SDK 可直接用。本次不展开。

## 3. 差距清单：pi-moon 里没有 Go 成熟对应物的能力

### 3.1 MoonBit async 任务组语义 → 需自建单 goroutine 驱动器（最大的设计级差距）

pi-moon 依赖 `moonbitlang/async` 的三条性质：**结构化并发**（任务组返回时全部子任务已终止；任一子任务出错全组取消）、**协作式单线程调度**（reducer 归约期间没有 `await`，effect 读 state 时不会被打断，`Dispatch.send()` 同步归约即可保证一致）、**取消信号**（像错误一样传播、能触发 `defer`、但不能被 `catch`，所以「读循环里不要 catch 掉取消」）。

Go 是抢占式多线程：goroutine 之间没有协作式让出点，`context.Cancel` 是普通值，任何代码都能吞掉。直接把 `async fn` 翻成 `go func()` 会在 state 上产生数据竞争。对应做法：

- **一个 goroutine 跑整个环**（外部 action 队列 + deferred effect 队列都在它上面 `select`），effect 在自己的 goroutine 里跑但只通过 channel 回传 action；reducer 只在环 goroutine 执行 —— 等价于 MoonBit 的「run-to-completion dispatch」。
- effect 启动时**快照**所需 state（prompt / messages / tools / hooks），不共享 `AgentState` 指针。
- 取消：`context.Context` 传到每个 effect；`ProviderHooks.should_abort` 对应 `ctx.Done()` 轮询（pi-moon 现在每 50–100ms 轮询，可原样保留）。
- `errgroup` 只用于 effect 内部的子任务（如并行工具批次），不用于环本身。

这不是「没有库」的问题，而是「没有语义等价物」——必须重写驱动器并用现有 `async_safety_wbtest` + `model_check_wbtest` 的语料重新验证（P1–P5 性质与穷举器可以原样移植，它们只依赖 reducer）。

### 3.2 Windows 控制台：代码页与 VT

`tty.c` 做三件事：`_isatty`、`SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING)`、`SetConsoleOutputCP(65001)` + 退出还原。Go：`golang.org/x/sys/windows` 有 `GetConsoleMode/SetConsoleMode` 与 `SetConsoleOutputCP`（代码搜索命中 2 处）；`x/term.IsTerminal` 替 `_isatty`。差距很小，但**行为回归风险在**（§5.4 R4）：Go 程序在 Windows 上默认不切代码页，`os.Stdout.Write` 的 UTF-8 字节在 936 代码页的控制台里同样会乱码，必须同样显式切换。ReadConsoleInputW 当前不需要（无 TUI）。

### 3.3 CJK 宽度与 diff 渲染：当前不存在，Go 有现成件

见 §1.3 第 2 点。若迁 Go 后要补：宽度用 go-runewidth + uniseg（§2.5）；diff 用 sergi/go-diff v1.4.5（2,094★，MIT，diff-match-patch 算法）或 aymanbagabas/go-udiff v0.4.2（235★，BSD-3，统一格式 diff，2026-11-23）；pmezard/go-difflib（431★）2023 年后无推送，不选。

### 3.4 ext 宿主行协议：协议本体要直译，宿主不动

`core/rpc`（235 行）与 `core/ext/serve.mbt` 的 stdio 适配是纯逻辑：跨块攒行、跳过 `log` 噪音与非 JSON 行、`id` 自检、`fatal` 标死、一次一条在途。Go 用 `bufio.ReadWriter` + `encoding/json` + `sync.Mutex` 直译即可；`ext_host.mjs` / `tool_host.mjs` 与它们的嵌入生成脚本（`embed-host.mjs` → `go:embed`）原样保留。Windows 上建 `node_modules` junction 的逻辑（普通用户无符号链接特权）在 Go 里用 `os.Symlink` 失败后回落 `cmd /c mklink /J`，或在宿主脚本里保留现有做法。

### 3.5 SSE 细节：多行 data、CRLF、两拍 usage、idle 语义

pi-moon 的 `parse_sse_line` 与 `anthropic_sse.mbt` 有几处经验规则是 MoonBit 侧踩出来的：只认单行 `data`；解码只看 data JSON 的 `type`（兼容省略 `event:` 行的网关）；usage 两拍「按字段非零替换」；`stop_reason` 到错误类型的映射（`refusal` / `model_context_window_exceeded`）；空闲按「无模型事件」判定（心跳 / 空包不续命）。官方 SDK 的 `ssestream` 处理多行 data 与 CRLF，但不提供「事件是否算进度」的判定，这一层要自己加；两拍 usage 的合并在 SDK 里不做（Anthropic 的 `message_start` 与 `message_delta` 各带 usage），要自己记。这些都属于「薄归一层」的工作，不是阻塞项。

### 3.6 js 后端：Go 没有对应物，是一项会丢的能力

README 的「两个后端，一份代码」：`--target js` 编出来的 CLI 在 Node 上是完整的 headless（真模型、八个工具、会话落盘），Web UI 仅 native。Go 能编 `GOOS=js GOARCH=wasm`，但没有 `os/exec`、没有真实文件系统（只有 `syscall/js`），等价能力不存在。如果 Node 后端没有真实用户，这是可接受的损失；如果有，迁移前要确认。

### 3.7 其它需要直译的纯逻辑（无库、也不该找库）

`core/compact` 切点算法、`core/loop` 两张表与 safety 不变量、`core/trace` tip 规则、`core/tools` 的截断标记格式（`truncate_middle` 的 `[... ]` 标记只在 `core/tools` 一处定义，页面依赖 `find_truncation_marker`）、`core/context` 的 prompt 段渲染、`core/session` 的投影与校验规则。这些是 pi-moon 的「业务规则」，MoonBit 与 Go 都只能自己写；Go 侧的收益是工具链（`testing`、`go test -race`、`fuzz`）而不是库。

## 4. OpenAI Responses API 专项

### 4.1 与 Chat Completions 的能力差异（来源：openai-go README / `responses/api.md` / `docs/MIGRATION_4.0.0.md`，以及 openai/openai-node `docs/responses.md`，均 gh api 读取于 2027-01-02）

| 维度 | Chat Completions | Responses | 对 pi-moon 的意义 |
| --- | --- | --- | --- |
| 定位 | 仍在，但 v4 迁移指南列「Retired Chat Completions models」，README 把 Responses 称为主 API | OpenAI 官方迁移指南：「Responses is recommended for all new projects」 | 新增线格式应选 Responses，不是 Chat Completions |
| 输入 / 输出形状 | `messages[]`（role + content），`tool_calls` 挂在 assistant 消息上 | `input[]` / `output[]` 是**有序项**：message（含 phase：commentary / final_answer）、reasoning（含 `encrypted_content`）、function_call、内置工具调用项 | pi-moon 的 `Content` 需要扩一种「原样保留的输出项」，下次回传不能丢（openai-node 文档：「Filtering the output down to assistant messages can discard reasoning and tool-call items that later turns require」） |
| 系统提示 | `messages[0] = system`（或 developer） | `instructions`（顶层字符串）；用 `previous_response_id` 时**不自动继承**，要每次重发 | 与 pi-moon 「system prompt 放最前」等价，注意续轮要重发 |
| 对话状态 | 无状态，每次全量 | 可选有状态：`store: true` + `previous_response_id`，或 `conversation` 对象（`client.Conversations.*`） | 见 §4.2 |
| 工具 | 仅 function | function + 内置（web_search、file_search / vector stores、code_interpreter、computer_use、image_generation、shell、MCP）+ `ToolChoiceFunctionParam` | 内置工具在服务端执行，循环里出现新的输出项类型 |
| 推理 | `reasoning_effort` | `Reasoning{Effort, Summary}` + 输出里的 reasoning 项（可带 `encrypted_content` 以便无状态回传） | pi-moon 的 `LlmThinking` 增量对应 `response.reasoning_summary_text.delta` |
| 结构化输出 | `response_format` | `Text.Format`（`ResponseFormatTextJSONSchemaConfigParam`，支持 `Strict`、commentary phase） | 可直接映射 `text.format` |
| 用量 | `usage.prompt_tokens / completion_tokens / prompt_tokens_details.cached_tokens / completion_tokens_details.reasoning_tokens` | `usage.input_tokens / output_tokens / input_tokens_details.cached_tokens / output_tokens_details.reasoning_tokens / total_tokens` | pi-moon `TokenUsage` 五分栏两边都能填；注意 `input_tokens` 与 Anthropic 一样不含缓存（与 Chat Completions 的 `prompt_tokens` 含缓存相反） |
| 压缩 | 客户端自管 | 服务端：`ContextManagement{Type:"compaction", CompactThreshold}` 或 `client.Responses.Compact`（返回压缩后的 input 窗口，不含 reasoning，要开新链） | 与 `core/compact` 重叠，见 §4.3 |
| 流事件 | `choices[].delta`（content / reasoning_content / tool_calls 分片按 index） | `response.output_text.delta`、`response.function_call_arguments.delta/done`、`response.reasoning_summary_text.delta`、`response.output_item.added`、`response.completed / failed / incomplete` | 现有 `StreamAccumulator` 的「按 index 拼工具分片」在 Responses 里由 `CallID` + `arguments.delta` 承担，更简单；`completed / failed / incomplete` 三种终态要区分（`incomplete` 常见于 `max_output_tokens`） |
| 传输 | HTTP SSE | HTTP SSE + WebSocket 模式（`client.Responses.Connect`，lanes、`StreamID`，60 分钟连接寿命，16 个活跃响应 / 32 个命名流） | 单用户 CLI 用 SSE 即可 |
| 安全 / 存储 | — | `store` 默认值与数据保留策略要在采用前确认（openai-node 文档：「Confirm storage and data-retention settings before using server-linked state. Keep application-owned history if portability is important.」） | pi-moon 的会话 JSONL 是唯一事实来源，默认走 `store:false` |

### 4.2 状态化对话与服务端工具对 agent loop 的影响

pi-moon 的 loop 有五处假设「历史在本地」：

1. `core/session` 是唯一事实来源，`session patch` 用 append-only 投影改写历史；
2. `core/compact` 整份替换 `messages`，恢复后仍是压缩态；
3. `estimate_messages_tokens` 用本地 messages 估上下文占用决定压缩阈值；
4. 中途换模型 / 换 provider（`ModelChanged`）时全量历史要能发给新上游；
5. `tools.changed` 只追加差额声明，`declared_tools` 与 `head_tools` 的前缀缓存靠本地序列。

因此 **`previous_response_id` / `conversation` 不能作为默认模式**：一旦历史在服务端，投影、压缩、换模型都无法表达。推荐口径：**默认无状态**（`store:false`，每次发完整有序 input，与 openai/completions-responses-migration-pack 的默认一致），`previous_response_id` 只作为「同一 provider + 同一模型 + 未发生投影 / 压缩」时的可选优化，并且会话文件里要记下 response id 以便恢复。

服务端工具（web_search、code_interpreter、file_search、MCP、computer_use）对循环的影响：

- 它们在一次 response 内完成，输出项（`web_search_call` 等）直接出现在 `output[]`，**不产生客户端工具往返**；但 MCP 工具有 `mcp_approval_request`、computer use 有 `computer_call` 需要客户端回传 `computer_call_output`，这会走 pi-moon 现有的 `RunTools` 通路——需要把「服务端工具项」当作一种 `ToolOutcome` 来源。
- 必须把不认识的输出项**原样保留**（`json.RawMessage`），下次回传照抄；pi-moon 的 `Content` 要加一种「透传项」。这与 Anthropic 侧「thinking 块不回传（P1）」的缺口同源——两家都要求把上一轮的部分输出原样回传，内核需要一个通用的「provider 私有块」。
- `response.incomplete`（`max_output_tokens` 用尽）要映射成 pi-moon 的 `stop_reason=length`，而不是错误。

### 4.3 服务端 compaction 与 `core/compact`

Responses 的 `ContextManagement` compaction 与 `client.Responses.Compact` 能把压缩搬到服务端，但：只对 OpenAI 一家有效；压缩后的窗口「不含 reasoning、要开新链」（openai-node 文档「Continue after compaction」）；pi-moon 的会话文件记录的是「摘要 + kept」的本地消息序列。建议 **保留 `core/compact` 作为跨 provider 的唯一压缩路径**，Responses compaction 作为后续可选的 provider 特化（用它的前提是本地也能拿到压缩后的窗口并落盘，否则恢复不了）。

### 4.4 Anthropic 协议如何映射

| pi-moon 内核概念 | Responses（openai-go v4 类型） | Anthropic Messages（anthropic-sdk-go v2 类型） | 归一层要做的 |
| --- | --- | --- | --- |
| system prompt | `Instructions`（string） | `System []TextBlockParam` | 两边都发；Anthropic 中途 system 消息折进 text 块（现有口径不变） |
| user / assistant 文本 | `ResponseInputItemParamOfMessage(role, content)` / 输出 `message` 项 | `MessageParam` + `NewUserMessage(NewTextBlock(…))` | 无差异 |
| thinking | 输出 `reasoning` 项（可带 `encrypted_content`）+ `response.reasoning_summary_text.delta` | 输出 `thinking` 块（带 `signature`，必须原样回传）+ `thinking_delta` / `signature_delta` | pi-moon 当前不回传 thinking（P1）；两家都需要「透传块」才能打开 |
| tool call | `function_call` 项（`CallID`、`Name`、`Arguments` 字符串） | `tool_use` 块（`id`、`name`、`input` **对象**） | pi-moon 存参数为 JSON 文本；Anthropic 侧要解析成对象（现有口径：失败给 `{}`） |
| tool result | `ResponseInputItemFunctionCallOutputParam{CallID, Output}` | `NewToolResultBlock(toolUseID, content, isError)`；并行结果要合并进同一条 user 消息 | 现有 `anthropic_request.mbt` 的合并逻辑保留 |
| thinking 档位 | `Reasoning.Effort` | `ThinkingConfigParamOfEnabled(budget)` / adaptive + `OutputConfig.Effort` | 现有两套映射保留 |
| usage | `ResponseUsage` | `MessageDeltaUsage` / `Message.Usage` | 五分栏两边都能填；Anthropic 两拍要合 |
| 终态 | `completed / failed / incomplete` | `stop_reason: end_turn / max_tokens / tool_use / refusal / pause_turn` + `error` 事件 | 映射到 pi-moon `stop_reason` 与 `LlmErrorKind` |
| 错误体 | `*openai.Error`（`StatusCode` + 错误体 JSON） | SDK 错误（类型 + message；`overloaded_error` / `rate_limit_error` 无论码都按 Network 重试） | 现有 `http_failure` 文案格式 `http <code>: <type>: <message>` 保留，overflow 判定靠 message |

结论：Anthropic 侧用官方 SDK 后**代码量会下降**（请求体构造、SSE 解码、两拍 usage 合并都在 SDK 里），但 pi-moon 现有的 compat 规则（`requiresReasoningContent`、`maxTokensField`、`thinkingLevelMap` 显式 null 不发等）是网关经验，归一层要原样保留并作为「SDK 之上的薄层」。

## 5. 迁移策略

### 5.1 整体重写 vs 渐进绞杀

| 维度 | 整体重写 | 渐进绞杀（推荐） |
| --- | --- | --- |
| 周期 | 一次性 5–6.5 人月，期间功能冻结 | 按层推进，每层 2–6 周，MoonBit 侧可继续演进 |
| 风险 | 全部集中在切换日 | 每层有独立验收面；Web 前端全程不动 |
| 可回退性 | 差 | 每层保留「回到 MoonBit 实现」的开关（配置切 provider / 工具 / 存储） |
| 适用条件 | 团队决定彻底放弃 MoonBit | owner 想要 Responses / Go 生态红利，但不想一次性押注 |

pi-moon 的依赖是一条直线（common → message → compact → trace → action → state → loop → runtime → provider → cmd），这既支持「自底向上整译」，也支持「从最外层（provider）先换」。推荐后者：**provider 层先换**，因为它是最独立的 I/O 层、收益最直接（Responses / 官方 SDK），且可用现有 `provider_wbtest.mbt` 的 mock 上游语料做对照。

### 5.2 阶段划分与验收面

| 阶段 | 内容 | 验收面 | 工作量 | 前置 |
| --- | --- | --- | --- | --- |
| **0. 基线与语料** | 升级 Go 工具链到 1.26.x/1.27.x；用现有 MoonBit 实现录制 golden：每种协议的请求体（含 compat 变体）、SSE 原始流（含 CRLF / 心跳 / 两拍 usage / 分片工具调用）、`TokenUsage` 与成本、会话 JSONL 样本（含投影 / compact 记录）、Web 桥的帧序列 | golden 文件入库；`scripts/mock-anthropic-messages.mjs` 扩成 Go `httptest` 也能用的 mock 上游 | M | — |
| **1. provider 层（Go）** | openai-go v4 + anthropic-sdk-go v2 双协议自组装 + 薄归一层（事件归一、idle 语义、usage 合并、错误分类）；网关 / 长尾供应商用自研轻量 HTTP+SSE（直译现有 `parse_sse_line` / `anthropic_sse`）；可选用 zendev-sh/goai 做对照 | 现有 `provider_wbtest` 语料在 Go 侧全绿并与 golden 逐字节一致；对真实网关（magpie）实跑 `-p`；对 `reconcile-usage.mjs` 对账误差为 0 | L | 0 |
| **2. 内核直译** | common / message / action / state / loop / trace / compact / runtime（单 goroutine 驱动器）；移植 `loop_wbtest`、`runtime_wbtest`、`async_safety_wbtest`、`model_check_wbtest`（穷举器） | 穷举器在 Go 侧跑出与 MoonBit 侧相同的状态指纹集合与零违规；P1–P5 场景全绿 | L（偏大） | 1（effect 表需要 provider 接口） |
| **3. tools + sys** | 八个工具、截断、`execute_shell`（fd 直传 + 尾读 + Cancel/WaitDelay）、fs / tcp / term；Windows Job Object 树杀 | `tools_wbtest` 语料；Windows / Linux 双平台跑通长命令流式、超时保留 partial、中断杀进程、后台任务存活 | L | 2 |
| **4. session** | JSONL writer / 回放 / 投影 / JSON Pointer / JSONPath / `session get` / `session patch`；UUIDv7 | 用 MoonBit 产出的真实会话文件在 Go 侧恢复并续写，再用 MoonBit 读回，字节级兼容；`session_wbtest` / `transcript_wbtest` 语料 | L | 2 |
| **5. Web UI 服务端 + 桥** | `net/http` 路由、SSE 帧状态机（`pi_tool` 块、`message_start` 真实模型、15s keepalive）、会话注册表 / 绑定 / janitor、multipart、`go:embed` 页面 | **前端零改动**（§5.5）：`web/chat-demo` 产物不变，页面侧行为逐项对照 `PI_MOON_PATCHES.md`；`webpage_wbtest` 的帧序列断言 | M–L | 2、4 |
| **6. ext / rtools / rpc / packages / context** | bun 宿主 spawn、行协议、缓存键、`--ext` 选择、pi node_modules 解析、远程工具 TCP 客户端 | `serve_wbtest` 的假宿主协议组 + 真 bun 组；`rtools_wbtest` 故障剧本；70 个 pi 官方示例扩展装载成功率不低于现状（70/70） | M | 3 |
| **7. CLI 与收尾** | 参数解析、子命令、横幅、退出码；删除 `moon.*`、`*_js.mbt`、`scripts/moon.sh`、`cc-glibc231` | `main_wbtest` / `session_cli_wbtest` / `prompt_wbtest` 语料；README / docs 同步 | M | 1–6 |

只做「provider 层」= 阶段 0 + 1 ≈ 1.5–2 人月；全量 = 5–6.5 人月（不含前端）。

### 5.3 每阶段的「回到 MoonBit」开关

阶段 1–6 期间 MoonBit 实现仍是主路径，Go 侧以旁路进程或配置开关接入（例如 `PI_MOON_PROVIDER=go`）。切换顺序建议：provider（外部可观测、可对账）→ 内核（有穷举器兜底）→ 存储（有字节级兼容验收）→ Web（前端不动）→ 扩展。任何一阶段验收不过就停在那，不往下推。

### 5.4 风险登记

| # | 风险 | 影响 | 缓解 |
| --- | --- | --- | --- |
| R1 | **双协议支持差异**：openai-go v4 以 Responses 为主、Chat Completions 退居其次（且有「Retired Chat Completions models」）；anthropic-sdk-go 只有 Messages；两家的 thinking / 服务端工具 / 状态化语义都不同 | 归一层要同时养三种线格式（Responses / Chat Completions / Messages） | 现有 `Protocol` 枚举 + 五接缝的设计原样搬到 Go；每加一种线格式仍只加一个 variant 与五处 match；golden 语料覆盖三种 |
| R2 | **openai-go v4 强制 HTTPS**（远端 `http://` base URL 在鉴权前即失败） | 局域网明文网关（pi-moon 的主用法）走不了 v4 | 网关走自研轻量客户端（本来就有一份）；或钉 v3.74.0（无安全回移，不推荐长期）；或网关上 TLS |
| R3 | **Go 工具链**：本机 go1.25.7，openai-go v4 要 1.26+，grafana/ai-sdk 要 1.27.3 | 升级工具链是阶段 0 的硬前置 | 升到 go1.26.12 / go1.27.5（go.dev，2027-01-02），`go.mod` 钉 `go 1.26` |
| R4 | **Windows 行为回归** | 代码页 / VT 不切则中文乱码；进程树杀不干净（PowerShell 起的子进程成孤儿）；`.cmd` 垫片参数转义（issue #69939）；路径盘符语义、CRLF、NTFS mtime 延迟 | 保留 `tty.c` 的三件事（§3.2）；Job Object；保留「找真 exe」策略；把 win-ai-harness 那批 Windows 测试债的修法（路径同形换算、UTF-8 显式读、`Files.setLastModifiedTime`）直接搬进 Go 测试 |
| R5 | **Web 前端边界** | 页面依赖 `webpage_server.mbt` 路由表、`message_start` 带真实模型、`pi_tool` 自定义块与 `pi_tool_delta`、`: keepalive`、`x-pi-moon-*` 请求头、`/models` 形状、`/api/skills`、`DELETE /api/sessions/{id}` 语义 | 以 `PI_MOON_PATCHES.md`「未改动的部分（服务端约定）」为契约写契约测试；帧序列断言从 `webpage_wbtest` 移植 |
| R6 | **单线程事件循环语义**（§3.1） | 直译成多 goroutine 会引入数据竞争与竞态 | 单 goroutine 驱动器 + state 快照 + `go test -race`；穷举器与组合检验语料原样移植 |
| R7 | **会话文件兼容** | Go 写出的 JSONL 要能被旧二进制读，字段顺序 / 省略规则 / 数字格式都要一致 | 阶段 4 的字节级双向验收；必要时用 `json/v2` 的精确控制或手写编码 |
| R8 | **MoonBit 侧机会成本**（§6.2） | 继续投 MoonBit 也要付 `async → core/async` 迁移 + 手写 Responses | 这正是「现在开始阶段 0–1」的理由：两头都要花钱，花在有生态红利的一头 |
| R9 | **SSE 细节**（§3.5） | 心跳 / 空包续命、两拍 usage 合并错、多行 data | golden 语料 + `mock-anthropic-messages.mjs` 的 `--split / --ping / --crlf / --no-stop` 全部复用 |
| R10 | **扩展宿主** | 发现 / 缓存键 / 白名单 sidecar 的逻辑在 `.mjs` 里，Go 只做 spawn 与 RPC | 风险低；`host_script.mbt` 的同步测试改成 `embed` 一致性测试 |
| R11 | **双栈并行期的维护成本** | 每个 bug 可能要修两遍 | 阶段 1 验收通过后立即决定是否全面推进，并行期控制在 1 个阶段内 |
| R12 | **js 后端丢失**（§3.6） | Node 上的 headless CLI 没了 | 迁移前确认是否有人在用 `--target js` |

### 5.5 Web 前端不受影响的边界

前端只认这些，Go 服务端必须逐项保持：同源相对路径；`GET /models` 返回 `{data:[{id,display_name,owned_by,reasoning,thinking_levels}],default,default_thinking}`；`POST /anthropic/v1/messages` 的 SSE 帧（`message_start` 含 `model`、`content_block_start/delta/stop`、`pi_tool` / `pi_tool_delta` 自定义类型、`message_delta`、`message_stop`、`error`）；静默期每 15 s 一条 `: keepalive`；请求头 `x-pi-moon-session / model / provider / thinking / search`；`POST/DELETE /anthropic/v1/files{,/{id}}`（multipart 字段 `file`）；`/v1/tools/asr|tts` 回 501；`POST /api/abort`；`GET /api/skills`；`DELETE /api/sessions/{id}`（忙时 409）；`/chat` 静态文件与严格 CSP。构建链 `pnpm install --frozen-lockfile → rspack build` 不变，只是产物改由 `go:embed` 嵌入。

## 6. 结论

### 6.1 现在迁 Go 是否值得

- **整体重写：不值得。** 28.8K 行源码 + 18.1K 行测试的忠实移植约 5–6.5 人月，切换日风险集中；而 pi-moon 当前没有「必须换语言才能解决」的问题。
- **provider 层重建：值得，而且应该先做。** 理由有三：(1) owner 点名的三件事全在这一层——openai-go v4 的 Responses 是一等 API、服务端 compaction / Conversations / WebSocket 都在 SDK 里，anthropic-sdk-go v2 的 thinking 三态与 pi-moon 现状一一对应；(2) 在 MoonBit 侧实现 Responses 意味着第五条线格式全手写（请求体 / 流事件 / 用量 / 错误 / 透传项），2–3 人周，且没有类型保障；(3) 这层独立、可对照（现有 mock 上游 + 对账脚本），是风险最小的切入点。
- **全面推进的条件**：见 §0 第 4 条。条件不成立时，停在阶段 1–2（provider + 内核有 Go 版、MoonBit 版继续做主路径）也是合理终态——它相当于给 pi-moon 买了一张「随时可切」的票，代价约 3–4 人月。

### 6.2 继续投 MoonBit 的机会成本（实证）

- 语言：moonbitlang/moonbit-compiler **v1.0.0-rc3（2026-12-23）**，rc2（2026-12-07），此前是 v0.10.x；moonbitlang/core 同日发 1.0.0-rc3。语言本身接近 1.0。
- async 库：pi-moon 依赖 `moonbitlang/async@0.22.11`（2026-11-27；71★，Apache-2.0），**其 README 已宣布将被 `moonbitlang/core/async` 取代并建议新项目直接用后者**；`core/async/MIGRATION.md` 列出的破坏性变更（`TaskGroup` 非泛型、`@io.Reader` 拆成 `BinaryReader/TextReader/…`、`http` 顶层函数改返回 `MessageBody` 且 `run_forever` 回调签名改为 `(RequestHeader, ServerConnection)`、`socket.Addr` 改 struct、`process` 重定向改枚举 `ToFile/AppendFile/…`、`os_error` 改抽象类型）正好覆盖 pi-moon 的 `core/sys`（12 文件）、`core/provider/effect.mbt`、`cmd/pi-moon/webpage_server.mbt`、`core/ext/serve.mbt`、`core/rtools`。估 2–4 人周，且不是可选项。
- 生态：Go 侧本次核实的可用件（官方 SDK 两家、bubbletea 4.6 万★、chi 2.3 万★、tcell、doublestar、go-runewidth、google/uuid、ojg、MCP SDK）在 MoonBit 侧都没有等价物；mooncakes 的发布通道（mooncakes.io）能工作，但 async 这种核心库只有 71★。
- 发布通道：MoonBit native 依赖系统工具链（pi-moon 为 glibc 2.31 自带 `scripts/cc-glibc231/`，为 Alma 这类 glibc 2.32 机器遇到过 GLIBC_2.34 问题）；Go 是静态单二进制，`GOOS=windows GOARCH=amd64` 交叉编译一行命令。这一项在「手脚机器」部署（rtools 宿主目前要 bun + pi 装机）上是实打实的减负。

### 6.3 什么条件会改变结论

**把「按层绞杀」升级为「全面推进」**：
1. Responses API 成为 provider 主协议，且需要服务端工具 / Conversations / WebSocket 省 TTFT——MoonBit 侧手写成本随 OpenAI 迭代线性增长；
2. `moonbitlang/async` 停止维护，或 `core/async` 迁移在 pi-moon 上暴露出无法绕过的破坏（如 `spawn_orphan` / `redirect_to_file` 的等价物语义变化）；
3. Windows 进程树 / 控制台 / `.cmd` 垫片问题在 MoonBit 侧反复出现且修不动；
4. 需要把工具宿主以 MCP 对外暴露、或复活 TUI——Go 侧都是现成件；
5. 出现第二个开发者：Go 的招聘与 AI 辅助编码质量优势明显。

**把结论反转为「留在 MoonBit」**：
1. pi-moon 的上游永远只有 OpenAI 兼容网关 + Anthropic 两条线，且网关不上 TLS（openai-go v4 不可用，自研 HTTP 客户端的占比过高，SDK 红利缩水）；
2. `core/async` 迁移顺利（2 人周内完成）且 MoonBit 1.0 正式版按时发布；
3. Node（js）后端有真实用户，不能丢；
4. 团队愿意在 MoonBit 侧手写并维护 Responses 线格式。

## 附录 A · 外部事实清单（全部查证于 2027-01-02）

| 仓库 | stars | license | 最近推送 | 最新版本 | 来源 |
| --- | ---: | --- | --- | --- | --- |
| openai/openai-go | 3,584 | Apache-2.0 | 2027-01-01 | v4.17.0（2026-12-30） | gh api repos、README.md、api.md、responses/api.md、docs/MIGRATION_4.0.0.md、GO_VERSION_POLICY.md |
| anthropics/anthropic-sdk-go | 1,286 | Apache-2.0 | 2026-12-22 | v2.27.0（2026-12-22） | gh api repos、README.md、message.go、option/requestoption.go、tools.md |
| sashabaranov/go-openai | 10,815 | Apache-2.0 | 2026-11-23 | v1.44.0 | gh api repos + code search |
| zendev-sh/goai | 255 | MIT | 2026-11-28 | v0.11.0（2026-10-31） | gh api repos、README.md、go.mod、provider/{openai,anthropic}/*.go、provider/types.go |
| azrtydxb/go-ai-sdk | 2 | Apache-2.0 | 2026-12-07 | v0.11.0 | gh api |
| reboxjs/go-ai | 0 | Apache-2.0 | 2026-04-27 | —（fork of digitallysavvy/go-ai） | gh api |
| digitallysavvy/go-ai | 53 | Apache-2.0 | 2027-01-02 | v0.5.4 | gh api |
| grafana/ai-sdk | 268 | Apache-2.0（gateway 模块 AGPL-3.0） | 2026-12-31 | v0.1.0-alpha.5（2026-10-28） | gh api、README.md、go.mod |
| omnillm/omnillm | 4 | MIT | 2026-12-29 | v0.0.4 | gh api、README.md、go.mod |
| magicwubiao/go-magic | 37 | MIT | 2027-01-01 | v0.5.9 | gh api、README.md |
| nextlevelbuilder/goclaw | 3,751 | CC BY-NC 4.0 | 2026-12-26 | — | gh api、README.md、LICENSE |
| trpc-group/trpc-agent-go | 2,006 | Apache-2.0 | 2027-01-01 | v1.13.0（2026-12-04） | gh api、README.md、contents/model/openai/sdkv3/responses |
| cloudwego/eino | 13,981 | Apache-2.0 | 2026-12-14 | v0.9.24 | gh api |
| cloudwego/eino-ext | 851 | Apache-2.0 | 2026-12-30 | — | gh api、components/model/agenticopenai/README.md |
| henomis/phero | 80 | Apache-2.0 | 2026-12-31 | — | gh api、README.md |
| liliang-cn/agent-go | 11 | MIT | 2026-12-22 | v3（模块） | gh api、README.md |
| devalexandre/agno-golang | 30 | MIT | 2026-12-30 | — | gh api、README.md |
| tmc/langchaingo | 9,836 | MIT | 2026-12-30 | v0.1.22 | gh api |
| Protocol-Lattice/go-agent | 264 | Apache-2.0 | 2026-09-30 | — | gh api、README.md |
| go-kratos/blades | 827 | MIT | 2026-12-25 | — | gh api、README.md |
| agentscope-ai/agentscope-go | 99 | Apache-2.0 | 2026-12-31 | — | gh api、README.md |
| charmbracelet/bubbletea | 46,399 | MIT | 2027-01-01 | v2.5.0（2027-01-01） | gh api |
| charmbracelet/lipgloss | 12,194 | MIT | 2027-01-01 | v2.1.2 | gh api |
| gdamore/tcell | 5,253 | Apache-2.0 | 2027-01-01 | v3.6.0 | gh api |
| charmbracelet/x | 348 | MIT | 2027-01-01 | — | gh api（子包目录清单） |
| mattn/go-runewidth | 734 | MIT | 2026-12-31 | v0.0.34（tag） | gh api |
| rivo/uniseg | 752 | MIT | 2026-11-10 | v0.3.0（2022-07-26） | gh api |
| golang/term | 314 | BSD-3-Clause | 2026-12-09 | — | gh api |
| creack/pty | 2,136 | MIT | 2026-12-31 | v1.1.25 | gh api |
| tmaxmax/go-sse | 534 | MIT | 2026-11-06 | v0.12.0（tag） | gh api |
| r3labs/sse | 1,052 | MPL-2.0 | 2024-06-26 | — | gh api |
| gorilla/websocket | 24,885 | BSD-2-Clause | 2025-03-19 | — | gh api |
| coder/websocket | 5,645 | ISC | 2026-12-22 | — | gh api |
| go-chi/chi | 23,356 | MIT | 2026-12-07 | v5.5.0 | gh api |
| gin-gonic/gin | 89,916 | MIT | 2027-01-01 | v1.13.0 | gh api |
| labstack/echo | 32,932 | MIT | 2026-12-20 | v5.5.0 | gh api |
| gofiber/fiber | 41,265 | MIT | 2027-01-01 | v3.8.0 | gh api |
| google/uuid | 6,171 | BSD-3-Clause | 2024-11-14 | v1.6.0（2024-01-23） | gh api + code search NewV7 |
| ohler55/ojg | 959 | MIT | 2027-01-01 | v1.28.10 | gh api |
| PaesslerAG/jsonpath | 220 | BSD-3-Clause | 2024-07-26 | v0.1.1（2019） | gh api |
| evanphx/json-patch | 1,232 | BSD-3-Clause | 2025-12-15 | v4.13.0 | gh api |
| tidwall/sjson / gjson | 2,744 / 15,566 | MIT | 2026-12-30 / 2027-01-02 | — | gh api |
| bmatcuk/doublestar | 734 | MIT | 2026-12-26 | v4.10.9 | gh api |
| golang/sync（errgroup） | 942 | BSD-3-Clause | 2026-11-09 | — | gh api |
| sergi/go-diff | 2,094 | MIT | 2026-11-17 | v1.4.5 | gh api |
| aymanbagabas/go-udiff | 235 | BSD-3-Clause | 2026-11-23 | v0.4.2 | gh api |
| pmezard/go-difflib | 431 | NOASSERTION | 2023-05-30 | — | gh api |
| shirou/gopsutil | 11,950 | NOASSERTION | 2027-01-01 | — | gh api |
| modelcontextprotocol/go-sdk | 5,539 | MIT→Apache-2.0 过渡 | 2027-01-01 | v1.9.1（2026-12-07） | gh api、LICENSE |
| moonbitlang/async | 71 | Apache-2.0 | 2026-12-31 | v0.22.11（2026-11-27） | gh api、README.md |
| moonbitlang/core | 1,303 | Apache-2.0 | 2027-01-01 | 1.0.0-rc3（2026-12-23） | gh api releases |
| moonbitlang/moonbit-compiler | 718 | — | 2026-12-23 | v1.0.0-rc3（2026-12-23） | gh api releases |
| alecthomas/kong | 3,225 | MIT | 2026-12-28 | — | gh api |
| spf13/cobra | 45,000 | Apache-2.0 | 2026-12-19 | — | gh api |

其它非仓库来源：Go 稳定版 go1.27.5 / go1.26.12（`https://go.dev/dl/?mode=json`）；Go 1.27 新增 `encoding/json/v2`、`encoding/json/jsontext`（`https://go.dev/doc/go1.27`）；Go 1.26 / 1.27 的 `net/http` 无 WebSocket（两页正文均无该词）；`os/exec` 的 `Cancel` / `WaitDelay`（Go 1.20 起的文档语义）；`os/exec/lp_windows.go` 的 PATHEXT 处理与 `syscall/exec_windows.go` 的 batch 分支（go/go 源码）；Go issue #69939（.cmd 参数转义，open）、#79927（os/exec Job Object 提案，2026-11-23 关闭）；OpenAI Responses 语义来自 openai/openai-node `docs/responses.md`（gh api 读取）。

## 附录 B · 盘点时用的本地命令（供复核）

```text
git fetch origin && git log origin/master -1 --format='%H %ci'
Get-ChildItem -Recurse -Filter *.mbt | 按 *_wbtest.mbt 分组计行
rg -n -i 'cjk|wcwidth|readconsoleinput|raw mode' core cmd scripts --glob '!webpage_data.mbt'   # 零命中
git log --oneline --diff-filter=D -- 'cmd/pi-moon/tui*.mbt' 'vendor/tui'                         # 013837f
```
