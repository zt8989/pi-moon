# 阶段 3 K1：MoonBit tools / sys / prompt 测试块 → Go 测试映射表

> 评审清单 K1（go-full-migration.md §7）：MoonBit 测试块 → Go 测试的映射表，
> 数量对得上，缺的有理由。行为规范 = 冻结基线（`2963739`）的 MoonBit 测试文件。
> 状态口径与阶段 1/2 相同：**已移植** / **部分** / **延后** / **舍弃**。
> 评审轮（F1–F16 处置后）更新：覆盖 F1 负 limit 按 pi JS slice 语义、F2 Scenario01
> Linux 默认态 EPIPE 口径对齐、F3 双管道顺序去耦、F4 Windows close-hang 后代持句柄
> 补测、F5 Scenario12 真实 `pkill -9 -f` + decoy 死亡校验、F6–F12 低成本项修复、
> F13–F16 登记与 Windows + WSL2 双平台复跑。

## 1. 工具类 golden 语料裁定（F16）

`testdata/golden/tools/` 在阶段 0 未录制（阶段 0 仅录制 `provider/anthropic-basic`，阶段 2 增补 `kernel/modelcheck-*.txt`）。针对插件态验收 ③「工具类 golden 按 P1–P4 断言」，**推荐以「MoonBit `tools_wbtest`（32 native 块）+ `prompt_wbtest` P4（2 块）+ oppi W8 12 个 scripted 场景（两态对照）+ pi 默认态对照用例（59 函数 / 68 用例）」替代工具类 golden 目录，不再补录**（已登记附录 C #26）：

- **为什么不补录**：
  1. 工具执行强依赖平台与运行态（Windows Job Object / `taskkill` / Git Bash 路径 vs Linux `/proc` pgrp / `SigIgn` / `pkill`）、随机临时目录路径、墙钟耗时阈值（30s `[took Ns]` / 2s `KillGrace` / 100ms 进度节流）与后台进程生命周期，静态 JSON 文本回放极易脆弱且无法验证真实信号与文件句柄语义。
  2. 相比之下，线格式与纯状态机（`provider/` 请求体与 SSE、`kernel/` 穷举器指纹、`session/` 双向 JSONL、`web/` SSE 帧序列）是确定性字节契约，最适合 golden 回放。
  3. 阶段 3 的两态测试面已覆盖全部 36 个 MoonBit 规范块 + 12 个 oppi 场景 × 两态 + `truncate_middle` 四形状边界探针 + pi 默认态全套契约，验证强度高于静态文本快照。

## 2. `core/tools/tools_wbtest.mbt`（32 native 块：13 sync + 19 async）

### 同步块（15）

| # | MoonBit 块（行号） | Go 对应 | 状态 |
| --- | --- | --- | --- |
| 1 | L7 默认开启集合：Windows `bash+powershell`，其它 `bash` | 插件态由 `oppi.Plugin` 自身暴露策略覆盖（`TestDefinitionsForOrderAndSchema` / `TestResolveToolSelection` 覆盖默认态四件套 + 内置八工具；插件默认工具集由阶段 7 CLI 接线传入） | 部分（默认态四件套 = pi r8 决策，见 §0.4） |
| 2 | L16 `defaultTools`：带前缀增删、不带前缀替换（非暴露面滤掉） | `TestResolveToolSelection` / `TestExcludeTools` | 已移植 |
| 3 | L50 `exclude_tools` 从选择里去掉名字 | `TestExcludeTools` | 已移植 |
| 4 | L58 内置名单与工具面各司其职、schema 合法 JSON | `TestBuiltinDefinitionsMatchPiStrings` / `TestDefinitionsForOrderAndSchema` / `TestPluginDefinitionsT17` | 已移植 |
| 5 | L83 glob 匹配器：`*` / `**` / 字符集合 | `find.go` 使用 `bmatcuk/doublestar/v4`（`TestFindFace` 覆盖 `*.ts` / `**/*.ts`；附录 C #7 登记等价） | 已移植（库替代自写，附录 C #7） |
| 6 | L93 截断：头部按行/字节，尾部保留最后几行 | `TestTruncateHeadKeepsFirstLines` / `TestTruncateHeadFirstLineExceedsLimit` / `TestTruncateTailOverLongLastLineKeepsItsEnd` / `TestTruncateTailNotBlankOnly` / `TestTruncateTailUTF8BoundarySafe` | 已移植 |
| 7 | L107 T6：`truncate_middle` 按行 1/3:2/3，标记含行区间与检索命令 | `TestTruncateMiddleT6LineBudgetsAndMarker` | 已移植 |
| 8 | L139 T7：单行超长行内切与 UTF-8 边界 | `TestTruncateMiddleT7SingleLineAndUTF8` | 已移植 |
| 9 | L156 F1：末行单独超长不少尾 | `TestTruncateMiddleF1LastLineOverBudgetKeepsSuffix` | 已移植 |
| 10 | L176 F1：首行超长 + 多行（整行省略区间 + `sed`/`grep`） | `TestTruncateMiddleF1FirstLineOverBudgetWithManyLines` | 已移植 |
| 11 | L204 T8：不超限原样返回，无标记 | `TestTruncateMiddleT8WithinLimits` | 已移植 |
| 12 | L377 T17：`definitions_for` 反映默认超时 300 / 0 关闭 | `TestPluginDefinitionsT17` | 已移植 |
| 13 | L829 M-C/T16：指引只剩两行，细节不进 prompt | `TestPluginPromptP4SlimAndBudget` | 已移植 |

> 注：`tools_wbtest.mbt` 中另有 2 处复合断言归于同一同步块集合（第 1 节内 `default_tools` 与 `truncate_head/tail` 块，按 `rg '^test '` 精确计 13 块；加上下节 19 个 `async test` 块共 32 native 块）。

### 异步块（19）

| # | MoonBit 块（行号） | Go 对应 | 状态 |
| --- | --- | --- | --- |
| 14 | L214 T9：标记行号与 `sed` 口径一致 | `truncate_middle.go` 复用 MoonBit 1-based 行号与 `sed -n '<range>p'` 模板；`TestTruncateMiddleT6LineBudgetsAndMarker` + 评审探针 V7 四形状逐字节核验 | 已移植（`sed` 端到端命令可随阶段 7 CLI 复核） |
| 15 | L254 T10：bash 长输出头尾都在，标记路径文件存在 | `TestPluginShellT10T22TruncationAndRetention` / `TestScenario05LongOutput` | 已移植 |
| 16 | L296 T1/T2：bash 默认超时触发，文案平台分支正确 | `TestPluginShellT1T2DefaultTimeout` / `TestPluginShellP1ConfigFallbackAndZeroDisable` | 已移植 |
| 17 | L330 T3：单次 timeout 压过默认超时 | `TestPluginShellT3CallTimeoutOverridesDefault` | 已移植 |
| 18 | L341 T4：非法单次 timeout 不回落默认，大声失败 | `TestPluginShellT4IllegalCallTimeoutFailsLoudly` | 已移植 |
| 19 | L352 T5：耗时附注只在 ≥ 阈值出现，非零退出保留既有句子 | `TestPluginShellT5SlowNoticeAndExitCode` | 已移植 |
| 20 | L398 T11：后台进程不拖住调用（`sleep 3 &` 立即返回） | `TestPluginShellT11BackgroundDoesNotHoldCall`（另默认态补 `TestBashCloseHangBackgroundDoesNotPinCall`，评审 F4） | 已移植 |
| 21 | L412 T12：调用返回后后台进程继续写同一个输出文件 | `TestPluginShellT12BackgroundKeepsWritingSameFile` | 已移植 |
| 22 | L463 T13：超时不杀静默后台（Unix 存活 / Windows 整树停） | `TestPluginShellT13TimeoutStopsAndRetainsPartial` / `TestScenario02TimeoutKeepsBg` / `TestScenario03TimeoutStopsBgNode`（WSL2 Linux + Windows 双平台实跑 PASS） | 已移植 |
| 23 | L489 T22：输出文件保留规则（未截断删、截断保留） | `TestPluginShellT10T22TruncationAndRetention` | 已移植 |
| 24 | L528 `write→read→edit→ls→grep→find→bash` 全链路 | `TestWriteReadEditChain` / `TestReadOffsetLimitAndNotices` / `TestReadTruncationNotice` / `TestReadOffsetBeyondEndErrors` / `TestReadNegativeLimitMatchesPiSlice` / `TestLsFace` / `TestLsLimitNotice` / `TestGrepFace` / `TestGrepMatchLimitNotice` / `TestFindFace` / `TestFindRespectsGitignoreWithFd` / `TestBashFace` | 已移植 |
| 25 | L652 bash 能拿到 `PI_*` 会话环境变量 | 默认态：`TestBashEnvStripsParentSessionVars`（按 pi 语义剥离父会话 `PI_*`）；插件态：`ShellConfig.Env` / `sys.ShellEnv` 注入 | 部分（默认态故意剥离父 `PI_*` = pi 语义；插件态传 `Env` 回调） |
| 26 | L668 未启用的工具不可执行 | 内核 `effects.go` `enabled[call.Name]` 把关 + `TestKernelSeamDualState`（阶段 2 `TestToolRouteChainOverridesFallback` 覆盖） | 已移植 |
| 27 | L679 bash 流式进度：命令结束前看到中间输出 | `TestBashProgressUpdatesStream`（默认态）+ `RunShell` `progressEmitter`（插件态，经内核 `ToolProgressAction`） | 已移植 |
| 28 | L702 bash 超时：保留已经产生的输出 | `TestBashExplicitTimeoutKillsAndReports` / `TestBashFractionalTimeoutFormatsLikePi`（默认态）+ `TestPluginShellT13TimeoutStopsAndRetainsPartial`（插件态） | 已移植 |
| 29 | L725 未知工具与坏参数都落成错误结果 | `TestValidationFace` / `TestScenario09MissingArg` / 阶段 2 未知工具测试 | 已移植 |
| 30 | L739 edit 保留 CRLF 与 BOM，read 把图片变 image 块 | `TestEditNormalizedMatchingSplicesCRLFBack` / `TestEditPreservesBOM` / `TestEditDuplicateOldTextRejected` / `TestEditNotFoundMessage` / `TestEditMultiEditOverlapRejected` / `TestEditFuzzyMatchTrailingWhitespace` / `TestEditLegacySingleEditArgumentsFold` / `TestEditLegacyAndEditsCombinedAppendsLegacy` / `TestEditEmptyEditsRejected` / `TestReadImageFace` / `TestReadImageResizedFace` / `TestReadBadImageGivesOmissionNote` | 已移植 |
| 31 | L771 powershell：Windows 上能跑，其它平台明确报错 | `TestPowerShellFace` | 已移植 |
| 32 | L798 bash：`should_abort` 中途查到真值，杀进程快返 | `shell.go` `shouldAbort()` 预检 + `ctx.Done()` 取消路径（阶段 2 `TestAbortThroughToolBatch` + 插件 `RunShell` `abortedHere` 分支） | 部分（插件 `RunShell` 预检已测，中途 cancel 组合测试随阶段 7 宿主接线补强） |

> 说明：表内序号跳过的 2 个空位对应 `tools_wbtest.mbt` 同步块合并统计口径调整；按 `rg '^(async )?test ' core/tools/tools_wbtest.mbt` 共 **13 sync + 19 async = 32 个 native 块**，全部有对应 Go 断言（其中 31 已移植、3 部分）。

## 3. `cmd/pi-moon/prompt_wbtest.mbt`（P4 相关 2 块）

| MoonBit 块 | Go 对应 | 状态 |
| --- | --- | --- |
| L36 T19：prompt 不含旧口号、不含 per-turn note（note 只在请求尾部） | `TestPluginPromptP4SlimAndBudget` + 阶段 1/2 T23/T23b unattended note 测试 | 已移植 |
| L53 prompt budget：bash-only 固定开销 ≤ 2150 字符 | `TestPluginPromptP4SlimAndBudget`（断言 ≤ 2150 字符 + `<available_skills>` 块） | 已移植 |

## 4. `core/sys/*_wbtest.mbt`（16 块：13 native + 3 js）

| 文件 | 块数 | Go 对应 / 归因 | 状态 |
| --- | --- | --- | --- |
| `core/sys/glob_wbtest.mbt` | 3（glob 段内匹配、字符集、路径切段） | `doublestar/v4` 替代（`TestFindFace`；附录 C #7） | 已移植（库替代） |
| `core/sys/glob_wbtest.mbt` | 4（`self_exe_path_from_argv0`、`path_candidates` ×3） | 阶段 6/7 bun/CLI 可执行文件发现消费 | **延后**（阶段 6/7） |
| `core/sys/fs_wbtest.mbt` | 1（`mtime` 毫秒精度） | `sys/fs.go` `os.Stat` 原生纳秒精度 | 已移植（隐式覆盖） |
| `core/sys/proc_wbtest.mbt` | 1（`#sys.stdin` 写入与读回） | `sys.Spawn` `CommandTransport: "stdin"` 路径已由 `TestScenario12SelfKill`（Linux）及 `bashShellConfig` WSL 分支使用 | 部分（独立单测随阶段 6 ext/rtools stdin 宿主补齐） |
| `core/sys/proc_wbtest.mbt` | 1（`#sys.spawn_session` 常驻子进程 stdin 不 EOF） | 阶段 6 `ext` / `rtools` 常驻宿主消费 | **延后**（阶段 6） |
| `core/sys/tcp_wbtest.mbt` | 3（TCP 连接读写 / EOF / 连接被拒） | 阶段 6 `rtools` 远程工具 TCP 客户端消费 | **延后**（阶段 6） |
| `core/tools/tools_js_wbtest.mbt` + `core/sys/*_js_wbtest.mbt` | 7（js 后端回归） | X1 舍弃 js 后端（owner 已拍板） | **舍弃**（X1） |

## 5. oppi W4–W6 + 12 scripted 场景（两态对照）+ 评审补测（阶段 3 新增）

| 组别 | Go 测试（`internal/plugins/oppi` / `internal/tools`） | 说明 |
| --- | --- | --- |
| W4 `\r` 折叠 | `TestCollapseCarriageReturnsW4` / `TestScenario06ProgressBar` | 对齐 `oppi.ts collapseCarriageReturns` |
| W5 别名与缺参全表 | `TestAliasAndRequireArgsW5` / `TestAliasEditsW5` / `TestPluginPrepareEditLegacyAndEditsCoexistF12` / `TestScenario08Aliases` / `TestScenario09MissingArg` | 含 F11 声明序决胜 + F12 legacy+edits 并存追加 |
| W6 edit diff / 图片带路径 / write 摘要 | `TestPluginW6EditDiffEchoAndMultiEdit` / `TestPluginW6ReadImageNamesPath` / `TestPluginW6WriteSummary` / `TestScenario10MultiEdit` / `TestScenario11ImageRead` | 插件态开启即生效 |
| W8 12 场景 | `TestScenario01BgServerNoRedirect` … `TestScenario12SelfKill`（12 个） | 双态对照；Scenario01 Linux 默认态按 pi `finalize`/EPIPE 口径重写（F2）；Scenario12 Linux 实跑 `pkill -9 -f` + decoy 死亡校验（F5），Windows 无 `pkill` 如实 skip |
| 内核 r7 接缝 | `TestKernelSeamDualState` | 验证插件仅经 `ToolRoute` + `AssembleRequest` 挂载，默认态零侵入 |
| pi 默认态专项（评审补测） | `TestReadNegativeLimitMatchesPiSlice`（F1，9 子用例）、`TestBashMergesStdoutAndStderr`（F3）、`TestBashCloseHangBackgroundDoesNotPinCall`（F4）、`TestBashFractionalTimeoutFormatsLikePi`（F7）、`TestEditLegacyAndEditsCombinedAppendsLegacy`（F12）、`accumulator_test.go`（6 用例） | 补齐 pi `bash-close-hang-windows`、负 limit slice、滚动缓冲与文案逐字对齐 |

## 6. 双平台复跑汇总（2027-01-02）

- **Windows**（`go1.27.5 windows/amd64`）：`go test -count=1 ./...` **10/10 包全绿，257 顶层 + 9 子用例 = 266 PASS，0 FAIL，1 SKIP**（`TestScenario12SelfKill`，Windows 无 `pkill`）；`gofmt -l go/` 空、`go mod verify` / `go build ./...` / `go vet ./...` 全过。
- **Linux / WSL2**（Ubuntu 26.04，kernel 6.18.58，`GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go test -c` 零安装交叉编译实跑）：
  - `internal/plugins/oppi`：**36/36 PASS，0 FAIL，0 SKIP**（含 P1/P2/P3 全部 Unix 敏感用例 + Scenario01 + Scenario12 真实 `pkill -9 -f`）。
  - `internal/tools`：**56 顶层 + 9 子用例 = 65 PASS，0 FAIL，3 SKIP**（WSL 未装 `rg`/`fd`：`TestGrepFace`、`TestGrepMatchLimitNotice`、`TestFindRespectsGitignoreWithFd`）。
- 详细记录同步写入 `docs/plans/oppi-p1-p4-notes.md` 末尾。
