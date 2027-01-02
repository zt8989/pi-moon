# oppi P1–P4 对账数字与运行记录

> 实施分支 `zt8989/oppi-p1p4`（基线 `a11d940`）· 对应计划：glm54-plan-oppi
> `docs/plans/oppi-p1-p4.md`（r2，d91061a）· 日期 2027-01-01。

## P4 固定开销 token 对账

口径：`ceil(chars / 4)`（与 `core/compact/compact.mbt` 同口径）。「每次调用固定
开销」= system prompt 字符数 + 每个声明工具的 `name + description + parameters`
字符数。场景：`-t bash`、无 AGENTS.md、技能清单含 `session` 一项（P4 后）。

| 项 | 基线 a11d940 | 本分支 | 差 |
| --- | --- | --- | --- |
| system prompt 字符 | 1901 | 1221 | −680 |
| 工具声明字符（bash 一项） | 470 | 733 | +263 |
| 合计字符 | 2371 | 1954 | −417（−17.6%） |
| 合计 token | 593 | 489 | −104（−17.5%） |

- prompt 变短来自会话指引六条瘦成两行（细节进 `session` 技能全文）+ 删
  「In addition to the tools above」句；工具声明变长来自 P1 的默认超时句与
  P2 的后台句（行为说明，净换模型少走错路）。
- per-turn 自主收尾 note（236 字符 ≈ 59 token）不计入固定开销：它只在该回合
  没人看时出现在**请求尾部**（Web 后台回合 / headless），head 与全部历史逐字节
  不变，自动前缀缓存仍命中。
- 取数测试：`cmd/pi-moon/prompt_wbtest.mbt` 的 `prompt budget`（断言合计
  ≤ 2150 字符，实测 1954 × 1.1）；基线数字由同一口径的临时探针在 a11d940
  工作树上量得，未入库。
- 与计划预期（≈0.22k，−58%）的偏差：实测只降到 0.49k。主因是计划只算到
  「新增的 <skill> 四行 ≈ 160 字符」，但 P4 后技能段不是新增四行，而是整个
  `<available_skills>` 块都进 prompt：说明三行（skills 用途 / 用 bash 加载 /
  相对路径解析，约 310 字符）+ 包裹与单个 `<skill>` 条目约 250 字符，实测
  整块约 560 字符（评审复测同数）；这是 pi 本来的技能清单口径，P4 无法省。
  指引段本身确实从 ≈1,480 字符降到 395 字符。这是实测值，预算断言按实测
  锁定。

## Linux（WSL）运行记录

环境：WSL2 Ubuntu 26.04（repo 快照在 `/tmp/pi-moon-oppi`，master 工作区未动；
自带 sysroot 提供临时 gcc/rg）。`moon test -p pi-moon/core/tools`：

- T11 `sleep 3 & echo started`：< 0.4s 返回，结果含 `started`（改前管道版
  会等满 3s —— 后台写端握住读端）。
- T12 截断输出 + `(sleep 1; echo bg-line; echo survived > marker.txt) &`：
  调用返回时结果无 `bg-line`；2.5s 后标记路径指向的文件里 `started` 与
  `bg-line` 都在，`marker.txt` 存在（改前 SIGPIPE，两样都没有）。
- T13 超时不杀静默后台：`m2.txt` 存在，文案含 `left running`。
- 流式进度：两条快照（`first` → `firstEsecond`）—— 退出前最后几字节由
  drain 后的补发进度覆盖。
- 全套 30/30 绿（含 T9 sed 行号端到端、T10/T22 保留规则）。

js 目标（Linux node 22）：`tools_js_wbtest.mbt` 3/3 绿 —— T15 的
`stdio: ['ignore', fd, fd]` 文件直写、`echo hi` / `exit 3` / 后台不拖住。
（Windows 上 js 测试受「js runner 路径」已知环境债限制，moon 无法自行
spawn node；Windows 冒烟以 native 为准。）

T14 e2e（`pi-moon --no-session -p`，真模型回合）：工具结果一返回 pi-moon
即退出，`pgrep -f "sleep 8"` 命中（后台进程活过 pi-moon 退出）；9s 后输出
文件 `output-1.log` 3003 行 —— 3000 条 fill、第 3002 行 `started`、第 3003
行 `late-bg`（退出后写入），`marker.txt` 内容 `survived`。

## Windows 运行记录

`moon check`（native + js）0 error；`moon test` 全套：core/tools 30/30、
core/provider 83/83、cmd/pi-moon 67/67、core/context 25/26（唯一失败是
R5-m6 的 symlink 用例，Windows 无符号链接权限，基线同样失败 —— 已知环境债，
与 core/sys mtime、js runner 路径同一类）。T11/T12/T13 的 Windows 分支：
T11/T12 冒烟通过；T13 走「整树被杀」分支（`m2.txt` 不存在 + 文案含
`including background jobs, were stopped`）。

---

## 阶段 3 Go 版双平台运行记录（2027-01-02，评审 F1–F5 修复后）

> 工具链：Windows `go1.27.5 windows/amd64`；Linux 侧采用零安装交叉编译法
> （`GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go test -c` 编译测试二进制后在
> WSL2 实跑）。分支：`zt8989/go-phase3-tools`。

### Windows 全量运行记录

- `gofmt -l go/`：空（clean）；`go mod verify`：`all modules verified`；
  `go build ./...` / `go vet ./...`：均 exit 0。
- `go test -count=1 ./...`：**10/10 包通过，257 个顶层用例 + 9 个子用例 = 266 PASS，0 FAIL，1 SKIP**。
  - `internal/tools`：59 顶层 + 9 子用例 = **68 PASS，0 SKIP**（含 F1 `TestReadNegativeLimitMatchesPiSlice` 9 组边界含 `{"limit":-1}`、F3 `TestBashMergesStdoutAndStderr`、F4 `TestBashCloseHangBackgroundDoesNotPinCall` 真 detached 后代进程持句柄返回、F7 小数超时与 pi 文案对齐、F12 legacy+edits 并存追加；`rg` / `fd` / `python` / `node` 均在 PATH 真跑）。
  - `internal/plugins/oppi`：**35 顶层（34 PASS，1 SKIP）**：T1–T5/T10–T13/T17/T22 + W4–W6 + Scenario01–11 + `TestKernelSeamDualState` + F11/F12 全绿；唯一 SKIP 为 `TestScenario12SelfKill`（Windows 无 `pkill`，如实跳过，由 Linux 侧覆盖）。
  - `internal/provider` / `internal/loop` / `internal/runtime` / `internal/compact` / `internal/trace` / `internal/state` / `internal/common` / `internal/message`：全部 PASS（provider 5 个 golden 回放 + kernel 2 个模型检测指纹语料全绿）。
- `-race` 与 `golangci-lint`：本机 Windows 无 gcc / golangci-lint，由 `.github/workflows/go.yml` 在推送后 CI 兑现。

### Linux（WSL2）交叉编译运行记录

- 环境：WSL2 Ubuntu 26.04（`Linux 6.18.58.1-microsoft-standard-WSL2 x86_64`），`/usr/bin/bash`、`/usr/bin/python3`、`~/.local/bin/node`、`/usr/bin/pkill` 可用；WSL 内未装 `rg` / `fd`（故 grep/find-gitignore 三用例按条件跳过）。
- 编译：`GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go test -c ./internal/plugins/oppi` 与 `./internal/tools`，均零错误。
- `internal/plugins/oppi`（`oppi.test -test.v -test.count=1`）：**36/36 PASS，0 FAIL，0 SKIP**：
  - P1/P2/P3 Unix 敏感用例全绿：`TestScenario01BgServerNoRedirect`（插件后台无重定向跨调用存活 200 + 默认态按 pi `finalize`/EPIPE 口径双平台对齐）、`TestScenario02TimeoutKeepsBg`（Unix 超时放过 `nohup` 后台并实测 HTTP 200）、`TestScenario03TimeoutStopsBgNode`（Unix 超时杀死不忽略 SIGINT 的 node）、`TestPluginShellT11BackgroundDoesNotHoldCall`、`TestPluginShellT12BackgroundKeepsWritingSameFile`、`TestPluginShellT13TimeoutStopsAndRetainsPartial`（Unix 后台存活 + `left running` 文案）。
  - `TestScenario12SelfKill`（F5）：**真实执行 `pkill -9 -f`**（`bash -s` stdin 传脚本避免 `bash -c`/`pkill` 自匹配，启动忽略 SIGTERM 的 decoy 进程 → 校验 decoy 存活 → `pkill -9 -f '[p]imoon-selfkill-<pid>'` → 校验 decoy 确实已死且测试进程与两态均输出 `survived`），PASS。
  - F11（有序别名声明序）与 F12（插件 `edits[]` 与 legacy `{oldText,newText}` 并存追加）PASS。
- `internal/tools`（`tools.test -test.v -test.count=1`）：**56 PASS，0 FAIL，3 SKIP**（59 顶层中 56 PASS + `TestReadNegativeLimitMatchesPiSlice` 9 子用例全绿；3 SKIP 为 WSL 无 `rg`/`fd`：`TestGrepFace`、`TestGrepMatchLimitNotice`、`TestFindRespectsGitignoreWithFd`）：
  - F1 `TestReadNegativeLimitMatchesPiSlice` 9/9 子用例 PASS（0 panic，与 pi JS `Array.prototype.slice` 逐字符一致）。
  - F3 `TestBashMergesStdoutAndStderr` PASS（无跨管道竞态）。
  - F4 `TestBashCloseHangBackgroundDoesNotPinCall` PASS（0.15s 返回，远低于 2s 阈值，后代进程 PID 正常回收）。
  - F7 `TestBashFractionalTimeoutFormatsLikePi` PASS。
