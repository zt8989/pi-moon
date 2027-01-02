# go-behavior-baseline：MoonBit 版 = 行为规范（冻结索引）

> 阶段 0 工作项 5（docs/plans/go-full-migration.md §3.1）。基线提交
> **2963739**（2027-01-01，P1–P4 已合入，与迁移计划 r2 的基线一致）。
>
> 自本索引建立起，下表所列文档描述的**可观测行为**（请求体、请求头、SSE 解析、
> 文案、文件格式、stdout/stderr 口径、退出码）以 MoonBit 版为准；Go 版
> （`go/`）对照它们与 `testdata/golden/` 语料实现与验收。

## 变更纪律

1. MoonBit 侧任何改变可观测行为的变更，**同一 PR 内**必须：
   - 更新本索引（文档行新提交号 + 一行说明）；
   - 重录受影响的 golden 用例（`testdata/golden/`），录制流程见
     [testdata/golden/README.md](../../testdata/golden/README.md)。
2. 纯重构 / 注释 / 测试内部改动（可观测行为不变）只更新提交号即可，语料不必重录。
3. Go 侧与规范的**有意差异**逐条登记在迁移计划附录 C，不在这里重复。

## 行为规范清单（冻结提交 = 各文档最后一次实质行为变更）

| 文档 | 规范覆盖 | 冻结提交 |
| --- | --- | --- |
| [docs/provider.md](../provider.md) | 双协议线格式（openai-completions / anthropic-messages）、pi 形状配置与解析优先级、compat 表、请求体、错误信封与分类、流与空闲语义、usage 台账与成本 | a11d940 |
| [docs/loop.md](../loop.md) | agent loop 三张表（迁移/接线/effect）、turn/step 容器、steer/followUp、tip 规则、轨迹树、防死循环 budget | 754dd2b |
| [docs/tools.md](../tools.md) | 工具暴露面与平台默认（Windows `["bash","powershell"]`）、P1 超时、P2 输出文件、P3 truncate_middle、P4 prompt 瘦身 | 2963739 |
| [docs/session.md](../session.md) | JSONL 记录格式、回放与 tip 重算、`session get` / `session patch`、JSON Pointer / JSONPath | a11d940 |
| [docs/compact.md](../compact.md) | 压缩切点算法、三触发、三守卫、小窗口夹紧、失败不改状态 | 90897b6 |
| [docs/context.md](../context.md) | AGENTS.md 一族发现、SKILL.md 注册表、`<skills>` 段、prompt 模板、启动横幅 | 90897b6 |
| [docs/async-safety.md](../async-safety.md) | P1–P5 性质、有限深度穷举器与状态指纹、组合检验 | 013837f |
| [docs/extensions.md](../extensions.md) | 扩展宿主协议与装载语义（阶段 6） | c311802 |
| [docs/remote-tools.md](../remote-tools.md) | 远程工具 TCP 协议与 --managed（阶段 6） | 209a6c4 |
| [docs/platform.md](../platform.md) | 平台差异（终端 / 代码页 / 进程树 / 路径语义） | 30dea8f |
| [docs/plans/oppi-p1-p4-notes.md](oppi-p1-p4-notes.md) | P1–P4 的对账数字、验收口径与 Windows 运行记录格式 | 2963739 |
| [web/chat-demo/PI_MOON_PATCHES.md](../../web/chat-demo/PI_MOON_PATCHES.md)「未改动的部分（服务端约定）」 | Web 后端契约：路由表、SSE 帧序列、`x-pi-moon-*` 请求头、CSP（§1.3 C5 的规范来源，阶段 5 消费） | e2f194f |

`docs/agents/*`（issue-tracker、triage-labels、domain）是流程文档，不是行为
规范，不入对照面。

## 阶段覆盖登记

每阶段结束时在此追加一行：阶段号、覆盖的规范条目、golden 用例、已登记偏差
（指向附录 C 行号）。

| 阶段 | 覆盖条目 | golden 用例 | 偏差 |
| --- | --- | --- | --- |
| 0（2027-01-02） | 索引建立：12 份规范文档冻结提交号（2963739 基线）；语料实录 provider.md 的 anthropic-messages 线格式与错误信封路径、context.md 的 prompt 组装（最小净化配置 + 内置 session 技能物化 + unattended 尾注）、tools.md 的工具 schema 与执行、loop.md 的两轮工具循环与 usage 台账 | `provider/anthropic-basic`（隔离环境录制，字节账本 + 三面交叉锚由 Go 冒烟测试守护） | 录制产物暂不含 events.jsonl（对照物定义留待阶段 1 详规）；CI web 产物步骤留待阶段 5；均为已登记的既定偏差，无新增行为偏差 |
| 1（2027-01-02，评审轮更新） | provider.md 的全部阶段 1 面：pi 形状配置解析（models.json 双形状 / auth.json / settings.json、内置 provider 表、解析优先级、`<ID>_API_KEY`）、compat 表 → goai 注入（七种 thinkingFormat × 档位、thinkingLevelMap 显式 null、maxTokensField、forceAdaptiveThinking + effort 映射）、anthropic 预算式（budget 表 + 总帽让位）与工具循环降级、system 折叠与中途 system、unattended 尾注双线注入（OpenAI 末条 system 消息 = T23、Anthropic system 末块）、请求体两轮逐字节一致（回放比对，Anthropic 线；OpenAI 线 golden 录制待办见下）、SSE 分块跨读、两拍 usage 非零替换、usage 六字段 + 成本公式、错误分类表（状态码 / anthropic 信封 / 流中 error 事件按协议分流 / overflow 不可重试含完整前缀 / stop_reason 矩阵七值）、TTFT/空闲（无模型事件）/总时长三守卫、重试不在薄层 | `provider/anthropic-basic`（语义回放：请求体逐字节、事件序列、usage 六字段与 usage.json 对齐）+ mock 全模式（分块跨读 / CRLF / ping 不续命 / no-stop / status 401·429·529）+ T23/stop_reason 矩阵/流中 error 双协议 httptest 用例 | 有意差异全部登记在迁移计划附录 C #11–#24（含 stream_options 恒发、reasoning_content 不回传、developer 降级、进度判定收窄等）；**magpie 实跑对账延期**：需真凭证与阶段 7 CLI 的 stderr 末两行，计划总验收清单 ② 兑现；tap 的二拍合并（附录 C #11）在阶段 2 消费 RunChat 前用真网关冒烟；**OpenAI 线 golden 语料未录**（无 mock-openai-chat.mjs），阶段 2 开工前补录 openai-completions-basic（两轮工具循环 + headless 尾注 + deepseek thinking） |
| 2（2027-01-03，评审轮更新） | loop.md 的三张表（迁移/接线/effect）逐条对照：turn/step 容器、steer/followUp 双列投递（W3 双发排队、obs-1 中止标志、僵尸收口补尾、QueueClear 留痕）、#77 usage 会话累计、#80 error_text 清理时机、tip 规则与轨迹树数据模型 + 渲染（四收口规则）、防死循环 budget、async-safety.md 的 P1/P4/P-Idle/P-Exec + 有限穷举器 + 状态指纹；compact.md 纯半部（切点算法/估算/夹紧/三触发判定/摘要消息标记）；common 枚举与策略函数、message 模型与六字段 usage；runtime 单序驱动器（单锁单序 = run-to-completion 泵、effect 快照 + 会合 Send、ctx 取消 + aborted 原子镜像、事件汇锁外送逢）；内核 effect 接线（RunAgent 折叠 RunChat、RunTools 批次编排含启用检查与中断合成、RunCompact 占位）；r7 插件接缝（ToolRoute 覆盖链 + AssembleRequest，核心默认空） | `golden/kernel/modelcheck-depth3-full.txt`（15 态）+ `modelcheck-depth5-abort.txt`（48 态）——**与 MoonBit 逐项一致**（临时 wbtest 提取对照后删除，冻结树零改动；对照曾抓出 dropFirst 整队列清空的真回归并已修）；provider golden 回放 67 项仍全绿 | rune 计数差异（token 估算与 Summarize 按 rune 而非 UTF-16，仅星体字符影响估算偏小）**待规划方补附录 C 行**；-race 待推远端后 CI 兑现（本机无 gcc）；compact 摘要 effect（summary.mbt + summarization_call）随 context/prompt 翻译与阶段 7 CLI 接线落地；trace.Append 每 O(N) 克隆的性能评估留阶段 7 |
| 3（2027-01-02，评审轮更新） | tools.md + platform.md 的阶段 3 全部行为（双态分离）：①`internal/sys` 进程/文件原语（Unix `Setpgid` 进程组与 `/proc` 前台筛选停机、Windows Job Object 无 `KILL_ON_JOB_CLOSE` 与 `taskkill /F /T` 回落、双路管道 `WaitIdle` + `FileTarget` 直写、路径恢复、UTF-8 损坏容错、shell/pwsh 定位）；②`internal/tools` 默认态 = pi 上游形态八工具（默认暴露面四件套 `read/bash/edit/write`、`powershell` 内置不进默认表、bash 无默认超时 + 滚动缓冲 + 超限落 `<tmp>/pi-<kind>-<16hex>.log` + 尾部 2000 行/50KB 截断 + 100ms 流式进度 + `read` 负 limit 按 pi JS slice 语义、归一化 edit + CRLF/BOM 还原 + legacy+edits 并存追加、大图缩放、`find` 优先 fd 尊重 `.gitignore`）；③`internal/plugins/oppi` 插件态 = MoonBit P1–P4 + oppi W4–W6（经 r7 `ToolRoute` + `AssembleRequest` 接缝零侵入挂载：P1 默认 300s/0 关闭/24h 上限/非法回落诊断 + Unix SIGINT→2s→放过 `SigIgn` 后台、P2 同文件直写 + 退出前有界尾读 + 100ms 进度 + 8MB 上限、P3 `truncate_middle` 2000 行/50KB 1/3:2/3 + `FindTruncationMarker`、P4 prompt 瘦身 ≤ 2150 字符预算、W4 `\r` 折叠、W5 有序别名与全表缺参报错、W6 edits diff 回显与图片带路径） | 工具类 golden 语料在阶段 0 未录制；阶段 3 以 MoonBit `tools_wbtest`（34 native 块）+ `prompt_wbtest` P4 2 块 + oppi W8 12 scripted 场景（两态对照）+ pi 对照默认态 59 函数（68 用例）+ 插件态 36 用例 + `truncate_middle` 四形状探针替代（推荐口径，详见 `go-phase3-wbtest-mapping.md` 与附录 C #26）；provider / kernel 既有 golden 回放仍全绿；**Windows + WSL2 Linux 双平台实跑记录**见 `docs/plans/oppi-p1-p4-notes.md` 末尾阶段 3 节 | 阶段 3 新增偏差登记在迁移计划附录 C #25–#30（Windows Job Object 不设 `KILL_ON_JOB_CLOSE`、图片管线与 pi 五处差异、流式解码器块中非法字节、终端三件事延后至阶段 7 CLI、工具类 golden 替代口径、`[took Ns]` 超时面同步口径说明）；默认态模型可见文案 5 处漂移（F7）已全部对齐 pi；Web 卡片补回标记按计划留阶段 5 接线（`TruncatedMiddle.Marker` + `FindTruncationMarker` 已就位）；`-race` / `golangci-lint` 待推远端 CI 兑现（本机无 gcc / golangci-lint） |
