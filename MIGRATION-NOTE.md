# MIGRATION-NOTE：JSONPath 四功能实施迁移交接（Windows → Mac）

- 时间：2026-01-01（Windows 关机前紧急收尾）
- 分支：`zhouteng/session-store-child-worktree-2`（基于 `zhouteng/session-store-integration` 的 child worktree，HEAD c2ff083）
- 规划文档：`/home/zhouteng/pi-moon-jsonpath-plan-glm54.md`（591 行，Windows 侧绝对路径，Mac 侧需 owner 重新提供或从 commit 信息恢复）
- 远端：`github.com/zt8989/pi-moon`

## 已完成（5 个 commit，全部在上述分支）

| commit | 内容 | 测试状态 |
| --- | --- | --- |
| `fa741a3` | feat(cli): 功能③ --session 缺省回落 PI_MOON_SESSION（session_target 三分支 + usage + guideline + docs + 3 个白盒测试） | 全绿（当时 284/284） |
| `8bffead` | refactor(session): transcript_json 拆出 transcript_entry_json / transcript_output，golden 锁逐字节一致 | 全绿（285/285） |
| `367484b` | feat(session): JSON Pointer 解析与树操作（RFC 6901，pointer.mbt + pointer_wbtest.mbt，§4.5 矩阵 A/B/C 单元 + 附录 B 解析正反例，14 例） | 全绿（299/299） |
| `13ae5f6` | fix(session): 严格解码补 content 块字段检查（text/thinking 的 text、image 的 url 非空字符串），红→绿验证完成 | 全绿（300/300） |
| `2647961` | wip(field): 功能②字段级寻址实现 + 9 个 e2e 测试（编译通过，有 1 例测试 panic 待查，见下） | 部分红 |

功能②实现部分要点（已在 2647961 落盘，代码可编译、既有 68 个 session 测试全绿）：

- `PatchOp` 扩展 `target_path / field_action / value`
- `parse_patch_ops`：path/value 结构性互斥规则（空串、无斜杠、~2、path+message 并存、value 无 path、delete 带 value、replace/insert 缺 value）
- `resolve_field_ops(file, ops, at)`：overlay 逐条叠加 → pointer 三语义改树 → 整条 decode_message_strict → op 改写为 action=replace + field 审计
- `project_record_line`：字段级记录输出 `field:{action, path, value?}`（键序 op,target,action,message,field,ts,by,reason）
- `apply_patch`：顺序预检按落盘动作 replace 口径（[整条 delete, field-*] 拒 / [field-*, 整条 delete] 放行），定位后调用 resolve_field_ops

## 未完成（按规划 commit 序）

1. **commit 5 收尾（当前阻塞点）**：新写的 9 个 e2e 测试中，`field insert_after：数组追加 / 中间插入 / 对象新键 / 已存在键拒` 一例 panic：`transcript_wbtest.mbt:1412` 附近 `Array::at` 越界（`file2.entries[1]`）。**疑因**：该用例的夹具只有 header + 2 条记录（user + assistant），而 `write_session_file` 写的 user 行……注意 `entries` 下标与 `ref.line` 不同步；insert_after 之后 `file2.entries` 结构未按预期增长（可能第一发 insert_after `/content/-` 后断言读的 entries[1] 是对的，但后续断言用了旧 file 变量，或夹具 assistant 行没有 toolResult 却被前面 delete 用例混淆——**需要实跑定位**）。其余 8 例（replace 基本盘 / delete 矩阵 / 类型矩阵 / 约束矩阵 / ops 叠加 / 做差 / 前向兼容 / R7-m2）**未跑到**（同执行文件在 panic 处中止），修完第一例后逐个跑绿。
2. **commit 6**：feat(session) JSONPath 子集解析与求值（`core/session/jsonpath.mbt`，规划附录 A 文法，~420 行 + 260 测试）。**未开始**。
3. **commit 7**：feat(cli) `session get --jsonpath` 过滤 + 子命令参数严格化（session_args，usage 小抄，guideline，docs）。**未开始**。
4. **commit 8**：perf(session) get 专用轻量回放（§5.9，跳过轨迹行解码，read_transcript 改调 replay_for_transcript；功能④完整缓存 owner 已拍板不做）。**未开始**。
5. 功能②③落地的连带中，③ 的 docs/guideline 已随 commit 1 完成；② 的 docs/session.md「字段级寻址」小节 + guideline 字段级用法句子 + main.mbt session_patch 注释补 path/value 形状——**未做**（规划 §4.7 后三行）。
6. 收尾要求：全量 moon test 绿（300 基线 + 新增）、moon check / moon info 干净、按 commit 拆分提交、不 push 不开 PR（由 owner 安排）、完成后交 GLM-5.4 评审循环。

## 测试状态快照

- commit 13ae5f6 时点：`moon test` 全量 **300/300 绿**，`moon check` 0 errors（warnings 为存量）。
- commit 2647961（WIP）：`core/session` 包 68 个测试里新增 e2e 有 1 例 panic，其余未跑到；**全量测试当前不可信，以修复后为准**。

## 下一步建议（给 Mac 侧接手 bot）

1. 先跑 `scripts/moon.sh test core/session` 复现 panic，定位 `field insert_after` 用例（transcript_wbtest.mbt ~1370-1446）。排查方向：夹具 `write_session_file` 的记录行拼接是否把 `\n` 落对了（`text = text + record + "\n"`，最后一条后也有换行，应该没问题）；`entries[1]` 在 insert_after 后是否仍是 assistant 条目（insert_after 是消息内容级插入，不新增 transcript entry，entries[1] 应不变——若 panic 在 apply_patch 之后的 read_transcript 返回上，先打印 entries.length()）。
2. 修绿 9 例 e2e 后，按规划 §4.7 补 docs/session.md「字段级寻址」小节、core/tools/defs.mbt guideline 字段级句子、cmd/pi-moon/main.mbt session_patch 注释，然后单独成 commit 5（把 WIP 2647961 用 `git commit --amend` 或在其上叠一个 finish commit，保持信息写明功能②）。
3. 接着做 commit 6（jsonpath.mbt，附录 A 文法是唯一权威：`$` 可省、`.name`、`[n]`/负下标/切片/`[*]`/并集/`[?(@.k==v)]`；不支持 `..`、函数、正则、脚本、模板；输出恒数组）→ commit 7（session_args 严格解析 + CLI 接线）→ commit 8（§5.9 轻量回放：replay_for_transcript，add/close/prompt.init/tools.changed 解析出 op 后立刻返回；行首 `{"op":"add"` / `{"op":"close"` 前缀预判整行跳过）。
4. 语法/语义/命名严格按规划，规划有矛盾停下来问 owner（已知一处已定案：父路径数字形 token 落对象按 RFC 6901 字面键，见 367484b commit 信息）。
5. 探针纪律：禁全盘 find；探针放 /tmp；测默认目录先 `env -u PI_CODING_AGENT_DIR`；勿写 ~/.pi/agent/sessions 与 ~/.pi-moon。

## 环境备注

- moon 0.1.20261218；`scripts/moon.sh` 包装（glibc 2.31 需 -lpthread，Mac 上可能不需要但用它最稳）。
- WSL 侧基线：master 基线 281 → 本次弧线起点 c2ff083（281/281 绿）。
