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
