# oppi 调研：Harness Leaderboard 上的 Pi 工具层优化，对 pi-moon 意味着什么

> 调研日期 2027-01-01 · 只读调研（未改任何代码）· 阅读基线 pi-moon `a11d940`（worktree 与 origin/master 相同；任务给出的 `9c286df` 之后是 3 个 usage 提交，不影响本文结论）。
>
> 主要来源：Hugging Face 文章《Introducing Oppi: A Pi plugin optimized for the harness leaderboard》（2026-12-17）、源码 `huggingface/oppi@7524422`（main，2026-12-28）、Harness Leaderboard Space 的 README 与 CHANGELOG（v0.1.25，2026-12-29）、本机 pi 1.10.0 的 `dist/` 与 `docs/`、两篇第三方复核（Sulat 2027-01-01、Antheia 对官方日志的摘译 2026-12-18）。来源清单见附录 B，pi-moon 证据索引见附录 C。

## 0. 结论

1. **oppi 没有新模型、新规划器，只是换掉了 Pi 的四个工具和 system prompt。** Pi 1.2.0 + 一个 464 行的扩展，榜单解决率 50.4% → 53.6%（全部模型与努力度平均），并列第 5 → 并列第 1。文章自己写明这不是 held-out 测量；榜单 CHANGELOG 进一步承认 Pi 基线跑在旧配置上，干净的 Pi↔Oppi 对比要等 Pi 重跑发布，目前还没发。
2. **文章的定性发现比名次有用，而且在 pi-moon 上能实证。** 用一个独立探针复现 pi-moon 的 shell 执行路径（同一版 `moonbitlang/async@0.22.11`），Linux 上确认了四个行为：(a) 不重定向的后台子进程会让工具调用一直等到它退出，而 `bash` 没有默认超时，所以可以无限挂起；(b) 调用返回后往继承的 stdout 写东西的后台服务死于 SIGPIPE，后续工作丢失；(c) 超时只 SIGTERM shell 本体，shell 正在等待的前台孙进程成为孤儿继续跑；(d) 忽略 SIGTERM 的进程会让「超时」最多晚 5 秒才返回。另有两处与文章发现直接对应的差距：Anthropic 路径的 thinking 不回放；prompt 里保留了「你可能还有别的工具」这句话。
3. **pi-moon 已经具备的不少。** 默认只暴露 shell、极小的工具 schema、失败必成显式错误结果、Linux 上超时不杀后台任务、超限输出落盘、压缩算法与 pi 一致、无日期注入。每次调用的固定开销约 0.55k token（仅 bash），已低于 oppi 的 0.82k 和 Pi 1.2.0 的 1.48k——但其中约 0.37k 是 pi-moon 特有的「会话自检/自改」指引，与大多数任务无关。
4. **oppi 不能直接当 pi-moon 扩展用。** pi-moon 的扩展宿主没有 `before_agent_start`（换不了 system prompt），钩子只有通知语义（改不了工具结果）。适用的改动应原生化到 `core/tools` 与 `cmd/pi-moon`；oppi 的两个副作用（取消流式工具输出、挤掉技能清单）与 pi-moon 的 Web UI 方向相反，不建议照搬。
5. **分档结果：** 建议尽快做 4 项（默认超时、后台进程不拖住/不打死调用、头尾截断、prompt 瘦身），值得做 9 项，不适用 5 项。全部落在具体包和函数上，验收面建议移植 oppi 的 scripted mock-LLM 场景测试。

## 1. 文章与源码事实

### 1.1 oppi 是什么

| 项目 | 事实 |
| --- | --- |
| 作者与时间 | Younes Belkada、Joel Niklaus、ben burtenshaw、Nathan Habib、Lysandre（harness-hub 社区文章），2026-12-17 |
| 形态 | Pi 1.2.0（榜单同一份 lockfile）+ 一个扩展 `extension/oppi.ts`（文章称 400 行，main 上现为 464 行）；作为 Pi 包分发：`pi -e git:github.com/huggingface/oppi` |
| 改动面 | 只替换四个内置工具（bash / read / edit / write）与 system prompt；模型、压缩、推理回放、会话、JSON 输出全部沿用 Pi |
| 仓库 | Apache-2.0，495 星，13 个提交，最后推送 2026-12-28；含 Docker 场景测试（12 个）、`tests/mock_llm.py`（脚本化的 OpenAI 兼容假模型）、Harbor 适配（`oppi_harbor/agent.py`）、榜单集成补丁（`integrations/hlb/`） |
| 维护态度 | 作者在 X 上回复：除非需求很大不打算积极维护，但移植到新版 pi「应该很容易」 |
| 榜单状态 | 2026-12-17 v0.1.18 上榜；2026-12-25 起 Overall 指数点估计最高（74.46），与 goose、Bionic、OpenCode、mini-swe-agent 并列第一 |

### 1.2 方法：从 15 万条轨迹到一张改动表

- **语料**：Harness Leaderboard 的全部试跑轨迹，约 2.4 TB、1800 万个文件、15 万条以上轨迹，公开 bucket 可下载。
- **工具**：trajectory analyser（HF Space，可通过 API 调用，`/llms.txt` 供 agent 自助）提供 15 个端点：只读 DuckDB SQL（`/api/sql`）、单条轨迹分页（`/api/trajectory`）、正则检索（`/api/grep`，最多 1500 条）、扫描（`/api/scan`，跑 `atif-scan`）、按任务/模型聚合等。`atif-scan` 是独立的轨迹扫描器，用来发现模型不当行为（榜单也用它做作弊审计）。
- **流程**：先让 agent 大规模分析失败轨迹，得出「必须做 / 不要做」清单，每条附证据轨迹；再让 agent 分析高分 harness 的设计决策；最后让 agent 据此写出一个 Pi 扩展。
- **核对**：榜单方在运行前检查了 oppi 代码里有没有任务名或答案材料，结论是没有。

### 1.3 两个 worked example（文章给出完整 API 调用）

| 案例 | 数据 | 根因 | 建议与估算 |
| --- | --- | --- | --- |
| OpenClaw 的安全停机 | Flint 上 594 次尝试中 208 次非零退出，其中 165 次（164 次失败）以「连续 3 次相同工具失败后停止」收场；同样的 grep 在 DeepSeek/GLM/Inkling 的 2,970 次尝试里命中 0 次 | 96 次是 `exec` 带了 `timeout` 参数被拒（正确名是 `timeoutSeconds`），62 次是把 shell 命令发给了缺 `action` 的 `process`；DeepSeek 也被拒（64 次）但会改调用，Flint 原样重复 | 接受 `timeout` 别名、让模型自己恢复；若这些停机的尝试按其他 harness 在这些任务上的通过率计算，Flint 从 5.6% 到约 9%（作者自称偏慷慨的假设估算） |
| oh-my-pi 的服务随会话消亡 | 5 个需要留驻服务的 Terminal-Bench 任务上，oh-my-pi 103 次尝试通过 43.7%，Codex/OpenCode/Claude Code/Pi 为 61.7–83.4% | 托管服务默认 `persist=false`，验证器连接时已被拆掉（"Connection refused"）；43 次启动了托管服务的尝试只通过 3 次（7%），其余 60 次通过 42 次（70%） | 非交互运行时让服务活过会话，或者明说会停；整体影响小（估算约 28 次通过），但这些任务上模型的成果在最后一步丢失 |

### 1.4 七条「不要」与七条「高分共性」

**不要（来自失败轨迹，各附证据路径）**

1. 不要杀 harness 起的后台进程，除非被要求。
2. 图片要连同文件名一起返回，否则模型会猜哪张是哪张（并行工具调用时尤其明显）。
3. 不要注入覆盖任务本身的指令（例如让模型信自己的日期胜过用户数据、强制联网搜索）。
4. 不要让工具静默失败，要大声失败。
5. 不要默认丢掉模型历史里的推理。
6. 不要提模型用不到的工具。
7. 不要给纯文本模型发图片。

**高分 harness 的共性（来自对头部 harness 的分析）**

1. 必须暴露 `bash` / `shell`。
2. 工具返回要谨慎，失败时尽量详细；错误要显式、点名期望的参数。
3. system prompt 尽量小，工具 schema 尽量小。
4. 给每条命令设默认超时，并在结果里说明。
5. 编辑后返回 diff 或片段：返回 diff 的 harness 模型随后重读文件的比例 9–12%，只回「成功」的是 15–27%。
6. 允许一次调用做多处编辑。
7. 长输出就地截断，保留头和尾，完整输出存文件（头尾约 1/3 : 2/3）。

### 1.5 oppi 的具体改动（按源码核对）

| 改动 | 文章/README 给出的证据 | 实现（`extension/oppi.ts`） |
| --- | --- | --- |
| bash 默认 300 秒超时 | Pi 一次 `tesseract` 调用吃掉 1800 秒预算里的 1641 秒 | `OPPI_BASH_TIMEOUT`（默认 300），上限 24 小时；超时值写进工具描述与 prompt；结果尾部附说明 |
| 超时只停前台，后台任务存活 | 杀后台进程的 harness 过不了服务型任务：openclaw 0–6% vs 其他 45–87%；deepseek-harness `nohup` 2/49 vs `setsid` 19/20 | 进程 `detached`（独立进程组）；超时时先对进程组发 SIGINT（多数后台作业忽略它），等 2 秒，再对剩余的非后台成员发 SIGKILL，最后杀 shell；Linux 用 `/proc` 的 `SigIgn` 掩码判断是否后台作业；Windows 无进程组，用 `taskkill /F /T` 整树杀并在文案里说明 |
| 输出写文件而非管道 | `&` 起且不重定向的服务在调用返回后死于 SIGPIPE（测试 `bg_server_no_redirect`、`timeout_keeps_bg`） | stdout/stderr 直接指向文件；只读退出那一刻之前的字节；多话的后台作业既堵不住调用也不会 SIGPIPE |
| 头尾截断 | 长输出里最后的错误在尾部的占 66%，第一个错误在头部的占 33% | 1/3 头 + 2/3 尾，按行切；中间标记给出省略字符数、行号范围、完整输出路径，以及 `grep -n` / `sed -n` 用法提示；上限 `OPPI_MAX_OUTPUT_CHARS`=12000 |
| 折叠进度条 | 每个 `\r` 帧都保留会浪费 token | 每行只留最后一个 `\r` 之后的文本 |
| 图片带文件名 | `Read image file [image/png]` 让模型猜 | 包装 Pi 的 read，把文本改成 `Image <path> [mime]` |
| 编辑返回变更行 | 只回「成功」导致重读 | 包装 Pi 的 edit，取 `details.diff`（上限 3000 字符）回显 |
| 一次多处编辑 | pi/openclaw 平均每次调用约 1.6 处编辑 | 保留 `edits[]`，schema 更短，prompt 要求「同一文件的改动放一次调用」 |
| 参数别名 + 缺参数报全表 | qwen-code `read_file {"path"}` 返回空串；Pi 会静默忽略 `file_path`/`cmd`/`old_string`/`timeoutSeconds` | `alias()`：`file_path`/`filePath`/`filename`/`file`/`absolute_path`→`path`，`old_string`/`new_string`/`old_str`/`new_str`/`old`/`new`→`oldText`/`newText`，`contents`/`text`/`data`→`content`，`cmd`/`script`→`command`，`timeout_seconds`/`timeoutSeconds`/`timeout_sec`→`timeout` 等；`requireArgs()` 缺参数时报出全部参数（类型、必填/可选）与未知参数 |
| 精简 prompt | Pi 1.2.0 prompt + 工具约 1,480 token（含一段 Pi 文档块）；其他 harness 5.6k–21.8k | prompt 约 230 token：一句自主收尾（「没人会回答问题：做到完、验证、简短总结」）、恰好四个工具、bash 的超时/截断/后台写法、一句「以任务与文件给出的事实为准」；上下文文件照拼 |
| 流式更新关闭 | 每个输出块都发 `tool_execution_update`，曾撑爆沙箱 64 MiB 输出上限 | 不发流式更新 |

oppi **保留**了 Pi 的：推理回放、会话与压缩、read 的限制与「当前模型不支持图片」提示、edit 的匹配与错误。

### 1.6 可量化的收益声明

| 声明 | 数字 | 出处 |
| --- | --- | --- |
| 解决率 | 50.4% → 53.6%（+3.2，全部模型与努力度平均）；并列第 5 → 并列第 1 | 文章 |
| 分模型（Pi → Oppi） | DeepSeek-V4.1-Flash high 68.4 → 73.9（+5.5）；GLM-5.3-Flash high 65.1 → 70.5（+5.4）；GLM low 57.1 → 61.7（+4.6）；DeepSeek low 67.4 → 71.4（+4.0）；Inkling-2-Mini max 43.8 → 47.7（+3.9）；Qwen4-35B-A3B high 53.6 → 56.9（+3.3）；Flint default 25.5 → 24.7（−0.8） | 文章 |
| 分基准 | 收益主要来自 Terminal-Bench 2.1：GLM/DeepSeek/Inkling +5.9 到 +7.7，DeepSWE +1.5 到 +4.6；Qwen4 相反（DeepSWE +4.6，TB +1.9）；Flint TB +1.1、DeepSWE −2.8 | 文章 |
| 成本 | 四个模型每次试跑贵 2–36%，Flint 便宜 27%；GLM 上 Pi 的 Overall 略高；Qwen4 上贵约 36%，Overall 排第三而 Pi 第一 | 文章 |
| 每次调用固定开销 | 约 1,480 → 约 820 token；system prompt 约 230 token | 文章 |
| 第三方独立重算 | 用全部已存尝试重算差距为 2.9 分，95% 区间 1.4–4.5 | Sulat，2027-01-01 |
| 第三方独立小样本 | Pi 1.12.0 + 8 个模型 × 5 个小任务 × 2 次：通过 56/64 → 54/64（噪声内）；「48,000 行日志」任务上读取 token 260 万 → 67 万（−74%），32 次全部修好 | Sulat |
| 机制类数字 | 尾部含最后错误 66% / 头部含第一错误 33%；编辑后重读率 9–12% vs 15–27%；平均 1.6 处编辑/调用 | 文章 / README |

### 1.7 依赖的基础设施

- **轨迹语料与查询面**：公开 bucket（2.4 TB）+ trajectory analyser Space（DuckDB、分页轨迹、正则检索、扫描）+ `atif-scan`。三者都是公开、免 token 的，任何 harness 作者都能用（本机访问 `hf.space` 域名需走代理）。
- **评测面**：Harbor 0.24.0（跑 Terminal-Bench 2.1 与 DeepSWE v1.1），HF Sandbox/Jobs/Inference Providers，沙箱内的计量代理（在 harness 之外测 token 与成本），每次试跑三尝试、95% CI、作弊审计。
- **Pi 的扩展 API**：`pi.registerTool`（同名覆盖内置工具）、`before_agent_start` 返回 `systemPrompt` 整体替换、从 `@earendil-works/pi-coding-agent` 导出的 `createReadToolDefinition` / `createEditToolDefinition` / `createWriteToolDefinition` / `getShellConfig` / `SettingsManager`。
- **Pi 的包分发**：`package.json` 的 `pi.extensions`、`pi -e git:…`、`pi install --local`。
- **用 agent 做分析**：三个阶段都是「让 agent 读轨迹、列清单、写扩展」，人负责核对。

## 2. 对照 pi-moon：已具备 / 差距 / 不匹配

### 2.1 实证：pi-moon 的 shell 工具在 Linux 上实际怎么表现

pi-moon 的 `bash`/`powershell` 工具（`core/tools/exec.mbt` 的 `collect_shell_stream` / `execute_shell`）用 `moonbitlang/async@0.22.11` 的 `@process.spawn` 起子进程，stdout/stderr 并到一根管道，读到 EOF 后 `process.wait()`。超时用 `@async.with_timeout` 取消任务组；进程层的取消是 `graceful_cancel(timeout=5000)`：对**子进程 pid** 发 SIGTERM（Windows 是 SIGBREAK），5 秒后 SIGKILL / TerminateProcess。

为了不靠推断下结论，我在 `/tmp` 写了一个独立探针，用同一版库复刻同样的读管道逻辑，跑了六个场景（A–F，探针源码与输出见附录 A）：

| 场景 | Linux（Ubuntu 20.04，bash 5.0；WSL） | Windows（MSYS bash） | 含义 |
| --- | --- | --- | --- |
| A：`sleep 4 & echo started`，不重定向，不给超时 | **调用等了 4008–4426 ms**（4 次运行），直到后台任务退出 | 873–2603 ms，没等 | 后台子进程继承了管道写端，EOF 迟迟不来。换成常驻服务且没有默认超时，就是**无限挂起** |
| A2：同上但重定向到 `/dev/null` | 3–8 ms | 788–2408 ms | 重定向就不受影响 |
| B：超时 1500 ms，静默（已重定向）的后台任务 3 秒后写标记 | 超时按时返回；**标记写出（存活）** | 标记未写（被一并停掉） | Linux 上超时**不杀后台任务**，已符合 oppi 的目标；Windows 整树杀 |
| C：超时 1500 ms，后台任务 3 秒后往继承的 stdout 写一行、再写标记 | 超时按时返回；**标记未写** | 标记未写 | 调用返回后读端已关，后台任务一写就死于 SIGPIPE，**后续工作丢失**（oppi 的 `bg_server_no_redirect` 同一失败） |
| D：超时 1500 ms，前台是 `sleep 3; echo > 标记` | 脚本没有继续（shell 已死） | 同 | 直接子进程被停掉 |
| E：只对外层 shell 发 SIGTERM，它正在等一个前台孙进程（`bash -c '…'`） | 纯 bash 复现（Ubuntu 26.04，bash 5.3）：外层死，**孙进程存活并完成工作** | 整树杀 | 超时后**前台孙进程成为孤儿继续跑**（C 层只 `kill(pid)`，不给进程组发信号）。注：`bash -c '单条简单命令'` 会直接 exec，此时信号会落到工作进程本身；复合命令、`make`、脚本包装器才会留下孤儿 |
| F：超时 1500 ms，shell 忽略 SIGTERM（`trap '' TERM`） | **3012 ms 才返回**（进程自己在 3 秒退出） | 1660 ms | 忽略 SIGTERM 的进程会被 5 秒宽限期拖住，最坏「超时 N 秒」实际 N+5 秒才返回 |

两个平台差异的来源是 MSYS/Windows 的信号与管道语义不同，不是 pi-moon 的代码分叉；榜单环境和 pi-moon 的主要服务端部署是 Linux，以上表 Linux 列为准。

### 2.2 逐项对照

判定说明：**已具备** = 行为与 oppi 的目标一致；**差距** = 不一致且值得补；**部分** = 有一半；**不匹配** = oppi 的做法与 pi-moon 的产品方向相反。

| # | oppi 的做法 | pi-moon 现状（证据） | 判定 |
| --- | --- | --- | --- |
| C1 | bash 默认 300 秒超时，描述与结果里说明 | `timeout` 参数说明写着「no default timeout」（`core/tools/defs.mbt:264`），`execute_shell` 不给就不设超时（`core/tools/exec.mbt:633`） | **差距**（§2.1 A：可无限挂起） |
| C2 | 输出写文件，后台作业既不堵调用也不 SIGPIPE | 输出走管道、读到 EOF 才返回（`exec.mbt:537-600`） | **差距**（§2.1 A、C） |
| C3 | 超时只停前台，后台任务存活 | Linux 后台存活 ✓（§2.1 B）；前台孙进程成为孤儿 ✗（§2.1 E）；忽略 SIGTERM 时多等 5 秒 ✗（§2.1 F）；Windows 整树杀且文案没说 | **部分** |
| C4 | 头尾截断 1/3 : 2/3，标记带行号与 grep/sed 提示 | `truncate_tail` 只留尾部 2000 行 / 50KB（`core/tools/text.mbt:128`）；超限时完整输出落盘 ✓，但提示只有路径（`exec.mbt:278`） | **差距** |
| C5 | 折叠 `\r` 进度条 | 无处理；`decode_bytes` 原样进结果，进度快照同样带全部帧 | **差距**（S） |
| C6 | 结果附注：`[timed out after X: … background jobs may have stopped … run again with a larger timeout, or in the background]`、`[exit code N]`、`[killed by SIG]`、`[took Ns]` | 有「Command timed out after N seconds」「Command exited with code N」「(no output)」（`exec.mbt:707/797/720`）；超时说明没有下一步指引，没有耗时附注 | **部分** |
| C7 | 图片带文件名 | `Read image file [mime]`（`exec.mbt:206`）；但 `read` 默认不暴露（`defs.mbt:28`） | **差距**（低优先；Pi 1.12 已内建） |
| C8 | 编辑返回变更行 | `Successfully replaced N …`（`exec.mbt:481`）；`edit` 默认不暴露，bash-only 下模型用 shell 改文件没有 diff 回显 | **差距**（低优先） |
| C9 | 一次多处编辑 | `edits[]` 已有（`defs.mbt` edit_parameters） | **已具备** |
| C10 | 参数别名、缺参数报全表 | 「缺少参数 command」（`exec.mbt:124`），只报缺的那一个，无别名 | **差距**（S） |
| C11 | system prompt 约 230 token，只列实际有的工具 | 约 470 token（仅 bash、无 AGENTS.md、无技能），其中 5 条会话 get/patch 指引约 370 token（`defs.mbt:232` 起）；保留「In addition to the tools above, you may have access to other custom tools」（`cmd/pi-moon/main.mbt:374`） | **部分**（固定开销已低，但有 60% 可省；「别的工具」句与发现 6 相悖） |
| C12 | 「没人会回答问题：做到完、验证、再总结」 | prompt 是「concise coding assistant running in a terminal」，headless `-p` 与 Web 后台回合都没有自主收尾指引 | **差距**（S） |
| C13 | 不注入覆盖任务的指令（日期、强制联网） | 无日期注入，无联网工具 | **已具备** |
| C14 | 工具大声失败、点名期望参数 | 失败都成 `is_error` 结果，文案具体；缺参数只报一个（见 C10） | **已具备**（C10 可补强） |
| C15 | 不丢历史里的推理 | OpenAI 路径按 `compat` 回放 `reasoning_content` ✓；Anthropic 路径 `thinking_blocks()` 恒返回空（`core/provider/anthropic_request.mbt:12`），预算式模型在工具循环里降级为「不发 thinking」，该轮等于没思考（`docs/provider.md` 已知边界） | **差距**（M；对应发现 5） |
| C16 | 不提用不到的工具 | 见 C11 的「别的工具」句 | **差距**（S） |
| C17 | 不给纯文本模型发图片 | `models.json` 只解析 `contextWindow`/`maxTokens`/`compat`/`cost`（`core/provider/config.mbt:260-362`），没有输入模态；Web UI 附件一律转 `Image` data URL 发出（`cmd/pi-moon/webpage_bridge.mbt:537`） | **差距**（S/M） |
| C18 | 暴露 shell、schema 最小 | 默认只有 `bash`（Windows 加 `powershell`），schema 248 字符（`defs.mbt:28`、`:264`） | **已具备**（比 oppi 更激进） |
| C19 | 压缩、会话沿用 Pi | 阈值 `window − 16384`、保留最近 20000 token（`core/compact/compact.mbt:30`）；窗口未知（`contextWindow` 缺省 0）时只靠溢出触发（`core/loop/compact_ops.mbt:67`） | **已具备**（建议 models.json 写全窗口） |
| C20 | 取消流式工具输出 | `ToolProgress` 每 100 ms 发尾部快照（`exec.mbt:605`），Web UI 工具卡片靠它显示 spinner | **不匹配**（见 §2.3） |
| C21 | prompt 挤掉技能清单（副作用） | `<skills>` 段是正式功能（`core/context/skills.mbt`） | **不匹配**（pi-moon 应保留） |
| C22 | 以 Pi 扩展形式装载（`registerTool` 覆盖内置 + `before_agent_start` 换 prompt） | 扩展宿主：`registerTool` ✅，`on` 只有通知语义，事件表里没有 `before_agent_start`（`docs/extensions.md`「还没接」） | **不匹配**（oppi 装不进 pi-moon；走原生实现） |
| C23 | 成本可计量 | 会话级 usage 累计 + 缓存计价 + 与网关台账对账（`docs/provider.md` usage 一节、`scripts/reconcile-usage.mjs`） | **已具备**（可作内部成本表） |

### 2.3 与 pi-moon 产品方向不匹配的部分

- **流式工具输出**：oppi 关掉流式是为了绕开榜单沙箱的 64 MiB 输出上限；pi-moon 的 Web UI 以工具卡片的实时输出为核心体验，且 pi-moon 自己已经把累积上限压到 8 MB（`max_stream_bytes`）。保留流式，#80 的「2 分钟无事件即收流」应用心跳解决（见 W7）。
- **技能清单**：oppi 整体替换 prompt 后技能清单消失（Sulat 实测，需要逐个 `/skill:<名字>` 调用）。pi-moon 的 `<skills>` 段是刻意设计，保留。
- **四工具面**：oppi 沿用 Pi 1.2.0 的四工具；pi-moon 与上游 pi 现版本一致默认 bash-only，更符合「最小 schema」的发现，不必回退。
- **无人值守假设**：oppi 的「没人会回答问题」对榜单成立；pi-moon 的 Web UI 有用户在场。这句只应加在 headless `-p` 和 Web 后台回合的 prompt 里。

## 3. 优化方案

档位口径：**S** = 1 天内、单包单 PR；**M** = 2–5 天、跨 2–3 个包；**L** = 1 周以上、跨子系统或依赖外部。

### 3.1 建议尽快做

**P1 bash 默认超时 + 结果附注（S）**

- 做什么：`shell_parameters()` 的 `timeout` 说明改为「默认 N 秒」；`execute_shell` 在未给 `timeout` 时用默认值；超时文案改成可行动的说明（停了什么、后台是否受影响、如何加大超时或改后台运行），非零退出与耗时 ≥30 秒都加附注。N 的取值建议 300 秒起步（与 oppi 证据一致），`settings.json` 增 `shell.defaultTimeoutSeconds`，Windows 文案写明后台任务一并被停。
- 为什么值得：§2.1 A 证明无默认超时时后台子进程可让调用无限挂起；headless 模式下没有任何东西能救（`--idle-timeout`/`--max-call-time` 只管 LLM 调用）。榜单证据是一条命令吃掉 91% 的时间预算。
- 落点：`core/tools/defs.mbt`（schema、描述）、`core/tools/exec.mbt` `execute_shell`、`cmd/pi-moon/main.mbt` 设置读取；`core/tools/tools_wbtest.mbt` 补「不给 timeout 也按时停」。
- 依赖与风险：与 #46（页面停止按钮接内核中断）互为兜底，建议同批；风险是长测试套件被截断（Sulat 复现过两例），靠文案指引 + 设置项 + 单次 `timeout` 覆盖化解。

**P2 后台进程不再拖住或打死调用（S/M）**

- 做什么：让工具调用在 **shell 退出**时返回，而不是在管道 EOF 时；读端在调用返回后不要立刻关掉，由一个脱离工具调用生命周期的排空任务持有直到所有写端关闭（数据丢弃或追加到完整输出文件）。
- 为什么值得：§2.1 A（挂起）与 C（SIGPIPE 杀死留驻服务）是服务型任务上的直接丢分点，文章与 README 的证据最硬（openclaw 0–6% vs 45–87%）。
- 落点：`core/tools/exec.mbt` `collect_shell_stream`（读循环的退出条件）、`core/sys/proc_native.mbt`（需要一种「任务组结束后仍存活」的任务，可参照 `spawn_orphan` 的做法）；`core/sys/proc_js.mbt` 同步。
- 依赖与风险：M 档。目标态是 oppi 的「stdout 直接指向文件」，但 `moonbitlang/async@0.22.11` 的 `spawn` 只接受管道（`stdout : &ProcessOutput`），需要给上游提 fd 重定向（Unix `dup2`、Windows `STARTUPINFO` 句柄）并升版；js 目标用 Node 的 `stdio: ['ignore', fd, fd]` 今天就能做。短期在 pi-moon 内用「shell 退出即返回 + 保活读端」即可覆盖 A 与 C，代价是每条留有后台写端的命令多占一个 fd 和一个任务，直到它们退出。

**P3 长输出头尾截断 + 可检索提示（S）**

- 做什么：`core/tools/text.mbt` 新增 `truncate_middle`（1/3 头 + 2/3 尾，按行切，单行过长时行内切）；`execute_shell` 改用它；标记写明省略了多少字符、第几行到第几行、完整输出路径，以及 `grep -n` / `sed -n` 用法。上限保持 50KB 还是降到约 12k 字符建议做成设置项（默认沿用 50KB，避免一次改动两件事）。
- 为什么值得：首个报错在头部的占 33%；Sulat 实测截断更小后嘈杂日志任务读取 token −74%。toolResult 会随后续每一步重发，更小的结果直接省上下文与缓存读费用，也延后压缩。与 #39（超大 toolResult 污染历史）同源。
- 落点：`core/tools/text.mbt`、`core/tools/exec.mbt`、`cmd/pi-moon/webpage_stream.mbt`（卡片展示截断标记）；`tools_wbtest.mbt` 补头尾各留一例。
- 依赖与风险：低。唯一的取舍是上限大小的默认值，见上。

**P4 system prompt 瘦身：会话自检指引移出固定开销（S）**

- 做什么：`prompt_guidelines("bash")` 的 5 条 `session get/patch` 指引（约 370 token）压成一行（「`PI_MOON_SESSION` 指向本会话文件，查看/修改方法见 `/skill:session`」），完整指引做成一个随 pi-moon 发布的技能（技能机制已具备；「内置来源」需要新增，或在装载时注入一条）；删掉「In addition to the tools above, you may have access to other custom tools」这句（发现 6）；headless `-p` 与 Web 后台回合加一句 oppi 式自主收尾。
- 为什么值得：每次调用固定开销从约 0.55k 降到约 0.2k token（−60%）；这是 pi-moon 自己的「最小 prompt」空间，oppi 已把 Pi 的压到 230 token；「别的工具」句与发现 6 直接相悖。
- 落点：`core/tools/defs.mbt` `prompt_guidelines`、`cmd/pi-moon/main.mbt` `build_system_prompt`、技能装载（`core/context/skills.mbt`，新增内置来源）、`core/context/prompts_wbtest.mbt` 的 prompt 快照。
- 依赖与风险：需要确认「会话自检/自改」能力的调用频次（可从历史会话 JSONL 统计 `session get`/`patch` 的出现率）；system prompt 是缓存前缀，改动会让存量会话的缓存首调用未命中，一次性。

### 3.2 值得做

**W1 超时停干净前台、放过后台（M）**

- 做什么：超时时对**进程组**发信号（SIGINT → 宽限 → SIGKILL 非后台成员），对齐 oppi 的 `stopForeground`。
- 为什么：§2.1 E 显示前台孙进程成为孤儿继续跑——超时后它还在烧 CPU、改文件，而工具已经告诉模型「超时了」；§2.1 F 显示忽略 SIGTERM 的进程会拖 5 秒。
- 落点：`core/sys/proc_native.mbt` + `core/sys` 的 native stub（已有 `tty.c` 的先例，加一个 `kill(-pgid)` 的 C 函数）；子进程需进入独立进程组（当前 `moonbitlang/async` 的 `spawn` 不暴露 `setpgid`，可先用 `setsid` 包装或给上游提参数）；Windows 保持整树杀。
- 依赖与风险：依赖 P1/P2；进程组信号在 pi-moon 自身作为前台进程组一员的终端场景下要测清楚（Ctrl-C 仍应同时打断 pi-moon 与命令）。

**W2 Anthropic 路径回放 thinking（M）**

- 做什么：`Content::Thinking` 带上服务端 `signature`（内核 + 会话编解码向前兼容），`anthropic_request.mbt` 的 `thinking_blocks()` 回传真块；预算式模型在工具循环里不再降级。
- 为什么：对应发现 5（不要默认丢掉推理），证据轨迹是 DeepSeek 高努力度在 Terminal-Bench 上的失败；pi-moon 文档已把它列为已知边界（「该轮等于没思考」）。pi-moon 的 OpenAI 路径已做到，Anthropic 路径没有。
- 落点：`core/message/message.mbt`、`core/session/codec.mbt`、`core/provider/anthropic_request.mbt`、`core/provider/anthropic_sse.mbt`；#40（Anthropic 桥保真）可挂靠。
- 依赖与风险：会话文件格式变化需兼容旧会话；伪造签名恒 400，所以必须原样透传。

**W3 模型输入模态与图片降级（S/M）**

- 做什么：`models.json` 模型项解析 `input`（如 `["text"]`/`["text","image"]`）；纯文本模型下，Web UI 图片附件与 `read` 的图片结果降级为一句说明。
- 为什么：发现 7；榜单上 Ripple 对图片直接 HTTP 400 结束运行，Grok Build 给纯文本模型发图是文章开篇的例子。
- 落点：`core/provider/config.mbt`、`cmd/pi-moon/webpage_bridge.mbt:537`、`core/tools/exec.mbt:206`；与 #42（PDF 附件）同批设计。
- 依赖与风险：低；缺省值按「支持图片」还是「不支持」需要定（pi 的缺省是不支持）。

**W4 `\r` 折叠 + 耗时附注（S）**

- 做什么：shell 输出每行只留最后一个 `\r` 之后的文本；进度快照同样处理；耗时 ≥30 秒加 `[took Ns]`。
- 为什么：进度条帧全部保留是纯浪费（Sulat 实测 200 帧进度条在 Pi 上约占 3,300 字符，oppi 压成一行）；耗时信息帮模型判断是否该改后台运行。
- 落点：`core/tools/exec.mbt`、`core/tools/text.mbt`。

**W5 参数别名 + 缺参数报全表（S）**

- 做什么：`bash` 接受 `cmd`/`script`/`command`、`timeoutSeconds`/`timeout_seconds`；缺参数时报出全部参数及必填/可选；`read`/`write`/`edit` 同步 `file_path`/`old_string`/`new_string` 等别名。
- 为什么：OpenClaw/Flint 的 165 次停机全部是参数名不对且原样重试；接受别名并点名期望，弱模型也能恢复。
- 落点：`core/tools/exec.mbt` 的 `argument_object`/`arg_string`/`execute_shell`。

**W6 read / write / edit 结果增强（S）**

- 做什么：`write` 回行数与字节数、`edit` 回变更行（上限 3000 字符）、图片文本带路径，对齐 Pi 1.12 已吸收的部分。
- 为什么：重读率 15–27% → 9–12%；只对 `-t read,edit,write` 用户生效，所以是「值得做」而非「尽快做」。
- 落点：`core/tools/exec.mbt` 的 `execute_read`/`execute_write`/`execute_edit`。

**W7 工具执行心跳（S）**

- 做什么：工具运行中即使没有输出也定期发一条「仍在运行，已 N 秒」的进度事件，喂给 Web UI 卡片。
- 为什么：#80（长工具 2 分钟无事件被收流）与 P1 的默认超时是同一簇问题；静默命令在 Web UI 上与挂起无法区分。
- 落点：`core/tools/exec.mbt` `collect_shell_stream`、`core/provider/effect.mbt` 的 `ToolProgress` 接线、`cmd/pi-moon/webpage_stream.mbt`。

**W8 工具契约回归测试（M）**

- 做什么：把 oppi `tests/scenarios.py` 的 12 个场景（`bg_server_no_redirect`、`timeout_keeps_bg`、`timeout_stops_bg_node`、`hang_no_timeout`、`long_output`、`progress_bar`、`image_read`、`multi_edit`、`aliases`、`missing_arg`、`self_kill`、`write`）移植成 pi-moon 的端到端用例：脚本化假模型（可扩展 `scripts/mock-anthropic-messages.mjs`，或走 OpenAI 兼容层）按剧本发工具调用，断言下一次请求里的 toolResult 文本、is_error、以及沙箱里的事后检查。
- 为什么：P1–P4 与 W1–W7 的验收面；oppi 的对照表（Plain Pi vs Oppi）就是这个测试的产出，改前改后各跑一遍就是可量化的前后对比。
- 落点：`core/tools/tools_wbtest.mbt`（纯函数部分）+ 新增端到端目录；Linux 与 Windows 各跑一遍（§2.1 的平台差异要进测试预期）。

**W9 固定开销与成本看板（S）**

- 做什么：一个小脚本：给定工具集与 AGENTS.md/技能，输出 system prompt + 工具 schema 的字符数与估算 token；配合现有 `scripts/reconcile-usage.mjs`，每次改 prompt/工具都记录前后数字。
- 为什么：文章最有迁移性的指标是「每次调用固定开销」；pi-moon 现在约 0.55k，P4 后约 0.2k，需要有地方看得见、防回潮。
- 落点：`scripts/`，复用 `build_system_prompt` 的输出。

### 3.3 不适用 / 不建议

| # | 内容 | 为什么不做 |
| --- | --- | --- |
| N1 | 把 oppi 当 pi-moon 扩展装载 | 宿主没有 `before_agent_start`，换不了 prompt；钩子只有通知语义，`tool_result` 改不了输出；oppi 还会挤掉技能清单。适用的改动走原生实现（§3.1–3.2） |
| N2 | 取消流式工具输出 | 与 Web UI 的工具卡片方向相反；pi-moon 已有 8 MB 累积上限；#80 用心跳（W7）解决 |
| N3 | 回到四工具面、照搬 300 秒等具体数值 | pi-moon 默认 bash-only 更符合「最小 schema」；超时默认值应是设置项并按 headless/Web 场景调 |
| N4 | 为上榜做 Harbor 适配、ATIF 轨迹、headless JSON 事件流 | L 档：pi-moon 目前没有机器可读的 headless 事件流，双 target 的 Linux 发布链路也未就绪；榜单对 pi-moon 的直接价值是方法而不是名次。远期可选 |
| N5 | 日期注入、强制联网一类「覆盖任务」的 prompt | pi-moon 本就没有，保持即可；P4 瘦身时顺带确认不新增此类句子 |

### 3.4 实施顺序与依赖

```text
P1 默认超时 ──┐
P2 后台不拖住/不打死 ──┼──► W1 进程组停干净（依赖 P1/P2 的超时与返回时机）
P3 头尾截断 ──┘
P4 prompt 瘦身（独立）
W8 契约回归测试（与 P1–P4 同批建立，作为验收面）
W7 心跳（与 P1 同主题，#80）
W2 thinking 回放（独立，#40）
W3 输入模态（独立，#42）
W4/W5/W6/W9（独立的小项，随时插队）
```

## 4. 基准与评测方法的可信度，及其对 pi-moon 的适用性

### 4.1 数字链

- 文章：+3.2 分（50.4 → 53.6），四个模型 +3.3 到 +5.5，Flint −0.8；成本 +2–36% / −27%。
- 官方日志（v0.1.18，2026-12-17）：同样的数字，并注明 Oppi 的代码在运行前查过任务名与答案材料。
- 第三方重算（Sulat）：用全部已存尝试算是 +2.9，95% 区间 1.4–4.5；在 Oppi 代码冻结后才上榜的两个模型（Qwen4 +3.3、Mistral 5 Nano Preview +1.6）是「旧任务上的新模型」，算部分 held-out，方向一致但幅度更小。

### 4.2 可信度评估

**可信的地方**

- 同模型、同权重、同努力度、同基准时间上限，三尝试，95% CI；基础设施失败重试后单列；作弊（读到隐藏测试/参考答案/联网取修复）判失败，用 `atif-scan` 扫且人工读每一份被标记的通过；并列由配对自助法判定而不是名次差。
- 全部轨迹公开，任何人可以复核收益来自哪里；文章主动写了 caveat。
- 机制类数字（尾部含最后错误 66%、重读率 9–12% vs 15–27%）来自大规模轨迹统计，且 oppi 的设计选择与这些比例一致。

**要打折扣的地方**

- **不是 held-out**：Oppi 是读着榜单同一批任务的失败轨迹设计的，文章和榜单都标注了。它证明「读失败轨迹、修工具层能涨分」，不证明换一批任务还涨。
- **Pi 基线混杂**：Oppi 跑在「今天的配置」上；Pi 的大部分 GLM 与一半 DeepSeek 尝试在 11 月 7 日之前，用的是 Pi 自己的回退窗口（128k，压缩点 111,616）与回复上限（16,384），依赖库也是 1.3.0/1.4.0 而非 lockfile 的 1.5.0；只有 Qwen4 格子是同配置。干净的 Pi↔Oppi 对比要等 `pi-rerun` 发布，v0.1.25（12-29）仍未发布。
- **版本漂移**：榜单钉 Pi 1.2.0，上游已到 1.12.0 并吸收了部分修复（图片带文件名）；作者也不打算积极维护 oppi。
- **成本方向不一**：四个模型更贵、一个更便宜；Overall 指数 70% 分数 + 30% 成本，参考成本被新入榜的 RLM 拉低后所有人的 Overall 都变了，名次对权重和新入榜者敏感。
- **独立小样本未见解题率提升**：Sulat 在 Pi 1.12.0 上 8 模型 × 5 任务 × 2 次是 56/64 → 54/64；同一测试里嘈杂日志任务的读取 token −74%——说明在最新 Pi 上，oppi 剩余的增益可能主要在「读得更少」而不是「解得更多」。
- **harness 效应远小于模型效应**：榜单 Lite 页写明同一批任务上模型之间差 10–30 分，而 harness 之间只有几分（Oppi 的 +3.2 已足以从并列第 5 到并列第 1），9 个 harness 统计并列第一。拿名次当目标会高估这些改动的意义，拿失败模式当目标不会。

### 4.3 对 pi-moon 的适用性

- **定性发现可直接迁移，且已在 pi-moon 上实证了两条最要紧的**（挂起、SIGPIPE）与两条相关的（孤儿前台进程、超时软 5 秒）。它们与模型无关，是进程与管道语义。
- **+3.2 分不能套到 pi-moon 上**：pi-moon 的默认工具面、prompt、用户模型都与榜单上的 Pi 1.2.0 不同；本文只承诺「补上已被证明会丢分的失败模式」。
- **成本指标可以自测**：pi-moon 的 usage 口径（输入/缓存读/缓存写/输出，与网关台账逐字段对账）正好对应榜单在 harness 之外计量的 token 与成本；P3/W9 的效果用「每次调用固定开销」和「每任务读取 token」两个数就能量化。
- **方法可以借用，成本很低**：pi-moon 的会话 JSONL 是唯一事实来源，`session get --jsonpath` 就是现成的轨迹查询面——统计 `is_error` 的工具结果、超时出现率、编辑后的重读率、挂起回合，就是榜单方法的缩小版。trajectory analyser 的 15 个端点公开免 token，可以直接查 Pi 在 pi-moon 目标模型（GLM-5.3-Flash、DeepSeek-V4.1-Flash）上的失败轨迹，按 §1.3 的三条调用照抄即可。
- **上榜单本身现阶段不划算**（N4）；若将来要做，前置条件是 headless JSON 事件流、Harbor 适配器、Linux 二进制发布，以及 models.json 写全 `contextWindow`/`maxTokens`/`input`（Pi 在榜单上正是因为缺这些而跑在回退配置上）。

## 附录 A　探针源码与输出

探针在 `/tmp` 下独立建工程（`moon.mod` 仅依赖 `moonbitlang/async@0.22.11`），`main.mbt` 的 `pump` 逐字对照 `core/tools/exec.mbt` 的 `collect_shell_stream`：`@process.read_from_process()` → `@process.spawn(group, "bash", ["-c", cmd], stdout=writer, stderr=writer)` → `read_some` 直到 `None` → `p.wait()`；外层用 `@async.with_timeout(ms, …)` 包住。标记文件用来判断进程是否存活并完成工作。

Linux 输出（Ubuntu 20.04 / bash 5.0.17 / glibc 2.31，需 `scripts/cc-glibc231` 包装；4 次重复运行数值一致）：

```text
== A: no timeout, bg job (sleep 4) inherits stdout
A exit=0 timed_out=false elapsed_ms=4426 bytes=8 text=[started]        # 4 次：4008 / 4053 / 4107 / 4426
== A2: no timeout, bg job redirected (sleep 4 > /dev/null 2>&1 &)
A2 exit=0 timed_out=false elapsed_ms=3 bytes=8 text=[started]           # 3 / 6 / 8
== B: timeout 1500ms; silent bg job writes a marker file 3s later
B exit=-1 timed_out=true elapsed_ms=1501 bytes=0 text=[]
== C: timeout 1500ms; bg job writes to inherited stdout 3s later, then a marker
C exit=-1 timed_out=true elapsed_ms=1519 bytes=0 text=[]
== D: timeout 1500ms; FOREGROUND child (sleep 3; marker) — does it outlive the stop?
D exit=-1 timed_out=true elapsed_ms=1501 bytes=0 text=[]
== F: timeout 1500ms; shell ignores SIGTERM (how long until the call returns?)
F exit=-1 timed_out=true elapsed_ms=3012 bytes=0 text=[]
B marker written (silent bg job survived the stop): true
C marker written (stdout-writing bg job survived): false
D marker written (foreground child survived the stop): false
```

场景 E（前台孙进程是否成为孤儿）用纯 bash 验证（Ubuntu 26.04 / bash 5.3.9；注意 `bash -c '单条简单命令'` 会直接 exec，所以用 `; true` 留住外层）：

```text
wrapper=3234 inner=3236 (child cmd: bash -c sleep 3; echo fg2-alive > …/pm-orphan-marker.txt)
wrapper died on SIGTERM
inner alive 0.3s after
inner finished
RESULT: grandchild SURVIVED the stop and completed its work
```

Windows 输出（原生构建，MSYS bash）：A 873–2603 ms（没等后台任务），B–F 都在约 1.5 秒超时返回（D 有一次 5565 ms），B/C/D/E 的标记全部未写——超时把后台进程一并停掉。

探针核心（省略了重复的 `match timeout_ms` 分支）：

```moonbit
async fn pump(command : String, dir : String, collected : Array[Byte], exit_code : Ref[Int]) -> Unit {
  @async.with_task_group(group => {
    let (reader, writer) = @process.read_from_process()
    defer reader.close()
    let p = @process.spawn(group, "bash", ["-c", command], stdout=writer, stderr=writer, cwd=dir)
    let mut reading = true
    while reading {
      match reader.read_some(max_len=8192) {
        None => reading = false
        Some(bytes) => for b in bytes { if collected.length() < 8 * 1024 * 1024 { collected.push(b) } }
      }
    }
    exit_code.val = p.wait()
  })
}
// run_shell: try { @async.with_timeout(ms, async fn() { pump(...) }) } catch { @async.TimeoutError => timed_out = true … }
// 场景：
//   A  "sleep 4 & echo started"                              无超时
//   A2 "sleep 4 > /dev/null 2>&1 & echo started"              无超时
//   B  "(sleep 3; echo alive > marker) > /dev/null 2>&1 &\nsleep 60"   超时 1500
//   C  "(sleep 3; echo x; echo survived > marker2) &\nsleep 60"         超时 1500
//   D  "sleep 3; echo fg-alive > marker3"                    超时 1500
//   F  "trap '' TERM; sleep 3; echo late"                    超时 1500
// 结束：@async.sleep(4000) 后检查各标记文件是否存在
```

## 附录 B　来源清单

| 来源 | 位置 | 取得方式 / 备注 |
| --- | --- | --- |
| 文章 | https://huggingface.co/blog/harness-hub/introducing-oppi-a-pi-plugin-optimized-for-the-har （slug 确实以 `-the-har` 结尾） | 直连与代理都在 TLS 握手失败；经 hf-mirror.com 的服务端渲染页提取全文，并用 Orca 浏览器读取的页面交叉核对（56 个关键短语全部命中） |
| 源码 | https://github.com/huggingface/oppi @ `7524422` | `git -c http.proxy=http://192.168.1.230:7893 clone` |
| 榜单 README / CHANGELOG | Space `harness-hub/harness-leaderboard`（v0.1.25） | hf-mirror raw 文件；代码仓库 https://github.com/huggingface/harness-leaderboard |
| Pi 1.10.0 | 本机 `node_modules/@earendil-works/pi-coding-agent` 的 `docs/extensions.md`、`dist/core/tools/{bash,edit,read,truncate}.js` | bash 无默认超时、尾截断 2000 行/50KB 且完整输出落盘、edit 只回「Successfully replaced N block(s)」、read 图片不带文件名 |
| 第三方复核 | Sulat（JP Caparas）2027-01-01；Antheia 对官方 v0.1.18 日志的摘译 2026-12-18；harness-hub.org 新闻稿 | 代理抓取 |
| 轨迹分析工具 | https://huggingface.co/spaces/harness-hub/traj-analyser（`https://harness-hub-traj-analyser.hf.space/llms.txt`）、https://github.com/huggingface/atif-scan | `hf.space` 域名本机需代理，本文未实际调用 |

## 附录 C　pi-moon 证据索引（行号以 `a11d940` 为准）

| 事实 | 位置 |
| --- | --- |
| 默认只暴露 shell | `core/tools/defs.mbt:28`（`exposed_tool_names`） |
| `timeout` 无默认值 | `core/tools/defs.mbt:264`（schema 文案）、`core/tools/exec.mbt:633` |
| 读管道到 EOF 才返回、进度只在其间发 | `core/tools/exec.mbt:537-608`（`collect_shell_stream`，`:605` 空快照不发） |
| 超时/中断文案 | `core/tools/exec.mbt:707`（timed out）、`:797`（exited with code）、`:720`（no output） |
| 尾截断与落盘提示 | `core/tools/text.mbt:128`（`truncate_tail`）、`core/tools/exec.mbt:278`、`:807`（`save_full_output`） |
| 进程取消只对单个 pid | `core/sys/proc_native.mbt:73`（`cancel`）、`:78`（`spawn`）；库侧 `moonbitlang/async@0.22.11` `src/process/cancellation.mbt`（`graceful_cancel`）、`src/process/unix.c:144-149`（`kill(pid, sig)`） |
| 图片/编辑/写入结果文案 | `core/tools/exec.mbt:206`、`:481`、`:351` |
| 缺参数文案 | `core/tools/exec.mbt:124` |
| prompt 组装与「别的工具」句 | `cmd/pi-moon/main.mbt:333`（`build_system_prompt`）、`:374` |
| 会话自检指引 | `core/tools/defs.mbt:219` 起（`prompt_guidelines`，bash 的 5 条约 1,480 字符） |
| Anthropic thinking 不回放 | `core/provider/anthropic_request.mbt:12`；`docs/provider.md`「已知边界」 |
| 模型配置字段 | `core/provider/config.mbt:260-362`（`compat` / `cost` / `contextWindow` / `maxTokens`，无输入模态） |
| Web UI 图片附件 | `cmd/pi-moon/webpage_bridge.mbt:537` |
| 压缩参数 | `core/compact/compact.mbt:30`；窗口未知时跳过阈值 `core/loop/compact_ops.mbt:67` |
| 扩展宿主能力 | `docs/extensions.md`「事件」表与「还没接」 |
| usage 口径 | `docs/provider.md` usage 一节；`scripts/reconcile-usage.mjs` |
| 相关工单 | #46（停止按钮接内核中断）、#80（长工具 2 分钟无事件收流）、#39（超大 toolResult）、#40（Anthropic 桥保真）、#42（PDF 附件） |
