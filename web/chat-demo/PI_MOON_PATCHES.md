# chat-demo vendor 补丁清单

chat-demo 源码直接 vendor 在 `web/chat-demo/`（上游 https://github.com/deepseek-ai/chat-demo ，当前基线 v0.1.4 / commit cdf9617）。所有改动都是**源码级补丁**（不是 magpie 那种运行时字节替换），构建产物由 pi-moon 的 Web UI 服务端嵌入服务。升级上游版本时按本清单重新套用。

## 1. rspack.config.ts — API 指向同源

`createConfig` 的 `apiOrigin` 默认值从 `'https://api.deepseek.com'` 改为 `''`。
页面全部请求（`/anthropic/v1/*`、`/models`、`/v1/tools/*`）由此变为同源相对路径，由 pi-moon 服务端应答。

## 2. src/index.html + src/i18n/{zh,en}.ts — 页面名

- `<title>API 使用 demo</title>` → `pi-moon chat`
- `appName: 'API 使用 demo'` / `'API usage demo'` → `pi-moon chat`（侧栏头部）

## 3. src/services/settings.ts — 本机免密钥

- 新增常量 `PI_MOON_DUMMY_KEY = 'pi-moon'`
- `useSettings` 初始 `apiKey: read(KEYS.apiKey) ?? PI_MOON_DUMMY_KEY`

页面启动即有 key，不再弹「输入 API Key」设置窗（服务端不校验 key）。

## 4. src/services/chat/store.ts — 请求头同步模型/开关 + 删会话解绑

`streamReply` 发请求前调用 `setStreamReplyHeaders()` 设置：

- `x-pi-moon-model`: 本轮模型（页面 UI 恒发 `deepseek-flash`，真实模型由头传给服务端；服务端只接受 `GET /models` 清单里的 id，其余值忽略并保持当前模型，见 issue #49）
- `x-pi-moon-thinking`: 深度思考开关
- `x-pi-moon-search`: 智能搜索开关
- `x-pi-moon-session`: 页面会话 id（issue #38，服务端据此把请求绑到对应的内核会话；首现自动新建内核会话即 #37）

另外 `removeSessionData` 在 `db.deleteSession(id)` 成功后 fire-and-forget 调 `unbindSession(id)`（服务端只解绑内核会话、不删文件；失败静默，不影响页面删除）。

pi-moon 服务端按这些头切换内核模型 / thinking level / 绑定会话。

## 5. src/services/api/client.ts — 请求头并入 streamMessage + unbindSession

新增模块级 `streamReplyHeadersSnapshot` 与导出 `setStreamReplyHeaders()`；`streamMessage` 的请求头并入该快照。

另新增导出 `unbindSession(id)`：`DELETE {API_ORIGIN}/api/sessions/{id}`，错误由调用方吞掉。

## 6. src/services/chat/reply.ts — message_start 带回真实模型

`applyEvent` 的 `message_start` 分支：`model: (event.message.model as ChatModel) || next.model`。
pi-moon 在 `message_start` 事件里回实际回答的模型 id，存进回复记录。

## 7. src/components/messages/AssistantMessage.tsx + module.css — 回复标注模型

回复操作栏（复制按钮前）在非流式时渲染 `message.model`（`.modelTag` 样式，灰色小字）。

## 8. src/services/chat/store.ts — 模型选择落在会话上（issue #51）

- `Session` 新增可选字段 `model? / provider? / thinkingLevel?`（随 IndexedDB 持久化；不升 DB 版本）。
- `createReply(session)` 从会话取模型与思考档位（未选回落旧的全局深度思考开关）；`AssistantMessage` 新增 `thinkingLevel?` 快照。
- `streamReply` 每轮从会话现读选择组装请求头：`x-pi-moon-model`（未选发空串，服务端保持默认）、`x-pi-moon-provider`（同名 id 消歧，未选发空串）、`x-pi-moon-thinking`（档位名；未选恒发空串 = 服务端保持默认档位，不回退 localStorage 的 `thinking` 开关——它对应的「深度思考」toggle 已被模型位取代，成了用户无法修改的隐藏值，回退会让不公布 `off` 的默认模型每轮刷忽略日志）、`x-pi-moon-search`、`x-pi-moon-session`。
- 新增 `setSessionModel(sessionId, { model?, provider?, thinkingLevel? })`：部分更新并持久化，下一轮发送生效；重新生成 / 编辑 / 续写 / 重试路径自动沿用会话值。
- `sendMessage(null)` 建新会话时应用欢迎页的待定选择（`usePendingSelection`，见 §9）。

## 9. src/components/chatInput/ModelPicker.tsx + services/models.ts — 模型位

- `services/models.ts`（新）：`useModelsStore`（清单 / 全局默认 / 各会话服务端默认）、`loadModels()` 解析 `GET /models`、`initModels()` App 启动调一次、`useServerDefault(sessionId)` 切会话时带 `x-pi-moon-session` 复取 `/models` 拿该会话默认、`usePendingSelection` 欢迎页（sessionId=null）待定选择。
- `ModelPicker`：composer 胶囊触发器（`模型显示名 · 档位`，未选显示「默认模型」；宽度不足只留图标——标签挂 ChatInput 的 `.toggleLabel`，由容器级 `collapsedToggles` 统一折叠，判定基准恒为展开态容器自然宽度，胶囊自身 `flex-shrink:0` 不吸收压缩，无反馈环抖动）。两级菜单（`useAnchoredPosition({ side: 'top', align: 'end', maxHeight: 320 })` 向上展开）：第一级「默认（服务端）」+ 按 `owned_by` 分组的模型列表；第二级为所选模型公布的 `thinking_levels`（≤1 档时跳过，`reasoning:false` 模型无二级菜单）。导出 `openModelPicker(sessionId)` 供阶段 2 的「+」菜单打开模型位。
- `ChatInput` 的「深度思考」toggle 被模型位取代（localStorage 的 `thinking` 开关不再是请求头来源：档位要么显式选在会话上，要么发空串跟随服务端默认）；「智能搜索」保留不动。

## 10. src/services/api/types.ts 等 — 类型放宽

- `ChatModel` 从两档字面量放宽为 `string`（模型 id 由服务端 `/models` 下发）。
- `AssistantMessage.model : string | null`、新增 `thinkingLevel?`；回复标注文案 `model · thinkingLevel`（§7 的 `.modelTag`）。
- `Select` 新增可选 `side`（菜单优先展开侧，默认 `'bottom'` 不改既有调用）。

## 11. src/components/chatInput/PlusMenu.tsx + services/server.ts — composer「+」菜单（阶段 2）

- `services/server.ts`（新）：`useServerStore { skills, status }`、`loadSkills()` 解析
  `GET /api/skills`、`ensureSkills()` 打开菜单时按需拉取（已就绪不重复拉，失败后下次
  打开重试）。
- `PlusMenu`：`Menu` 包 `IconButton(IconPlusOutline16)`，向上展开（`side: 'top'`），
  取代回形针并移到 functionRow 行首（toggles 之前）。四项：上传文件（回调打开
  ChatInput 持有的 hidden file input）/ 插入技能（二级列表 = `/api/skills`，行 title =
  description；服务端无技能时禁用并提示；拉取失败给重试行）/ 选择模型（调阶段 1
  导出的 `openModelPicker(sessionId)`）/ 新会话（`newChat()`）。
- `base/Menu.tsx`：新增可选 `side`（默认 `'bottom'` 不改既有调用）、`MenuOption` 新增
  `disabled / keepOpen / title`（二级面板切换与禁用提示用）。
- `ChatInput`：回形针 IconButton 删除；hidden `<input type=file>` 保留在 `.right`，
  经回调共享给 PlusMenu；「插入技能」在草稿**开头**插 `/skill:<name> `（内核
  `expand_skill_input` 只认前缀）并聚焦 textarea；拖放 / 粘贴附件路径不变。
- i18n：`plusMenu / plusInsertSkill / plusPickModel / plusNewChat / plusNoSkills /
  plusSkillsLoadFailed`（中英；「上传文件」沿用既有 `uploadFile`）。

## 12. src/components/session/*、src/components/trace/*、src/services/trace.ts — 会话页「对话 / 轨迹」标签页 + 轨迹记录表（阶段 3）

- `services/trace.ts`（新）：`TraceNode / TraceTree / TraceStats` 类型、`refreshTrace()`
  解析 `GET /api/sessions/{id}/trace`（按会话缓存，同会话并发拉取合并）
  `fetchTraceNodeDetail()` 解析 `…/trace/node/{nid}` 全文（行展开时对
  `has_more` 行按需拉）。
- `components/session/sessionViewState.ts`（新）：`tab : 'chat' | 'trace'` 按
  会话 id 记忆（仅内存；切走再切回停留原标签）。
- `SessionTabs`（新）：桌面在标题右侧的 tab 行、移动端在顶栏下方的分段控件，
  同一组件两副面孔，`role="tablist"`。
- `SessionView`：composer（ChatInput + caveat）从 MessageList 的 footer 提升到
  SessionView 自持 —— 切标签不重挂、草稿不丢；`MessageList.footer` 变为可选。
- `components/trace/TraceView.tsx`（新）：按内核 `trace_rows` 的四条收口规则
  （闭合关作用域 / `turn.start` 清栈 / `step.start` 先关旧 step / 非 steer 的
  `user` 清整栈）单遍建组（回合 → 步 → 事件，深度≤2）；行 = 状态图标
  + label + kind 片 + 耗时，有 detail 的行展开看摘要：llm 文本走 Markdown、
  其余走 `<pre>`；pending 行转圈图标、无耗时；空态 / 加载失败重试；滚动区
  `role="log"`。展开时若 `has_more` 自动拉全文接口并替换正文。
- `TraceTimeline`（3b）：Overview 时间轴，每轮一行 CSS 条形，按 `created_at`
  归一化到本会话首尾；助手条简化为单条 + 刻度（每个 `llm.result` 的起点）
  pending 只画开始刻度。
- 搜索（3b）：label / detail / message_head / meta 子串（不分大小写），含已
  折叠项 —— body 命中的行自动展开。
- 轮询：TraceView 挂载（= tab=trace）且流式期间每秒 `refreshTrace`；回合收尾
  由 `store.ts streamReply` 的 finally 再拉一次（不挂在 tab 上，提前预热缓存）。
- i18n：`tabChat / tabTrace / traceTabs / traceEmpty / traceSearchPlaceholder /
  traceShowFull / traceLoadingFull / tracePending / traceContext / traceTimeline /
  traceLoadFailed`（中英）。

## 未改动的部分（服务端约定）

服务端路由表（按匹配顺序，见 `cmd/pi-moon/webpage_server.mbt` 的 `web_handle`）：

| 方法与路径 | 行为 |
|---|---|
| `GET/HEAD /chat`、`/chat/`、`/chat/<file>` | 页面静态文件（`webpage.mbt`）：`/chat` 302 到 `/chat/`，产物 200 + 严格 CSP，`static/` 下 immutable 缓存；`/chat/` 下查不到的文件 404 |
| `GET/HEAD /`、`/?...` | 302 → `/chat/`（产物 index.html 用相对路径引资源，不能在根路径直服） |
| `GET /models` | 模型清单：`{data:[{id,display_name,owned_by,reasoning,thinking_levels}],default,default_thinking}`；`default`/`default_thinking` 按 `x-pi-moon-session` 取该内核会话当前模型 / 档位（没绑过 → 0 号） |
| `POST /anthropic/v1/messages` | SSE 流式对话（`x-pi-moon-session` 绑定的内核会话是真相，页面历史不进内核；同会话忙时新消息排队）。请求头：`x-pi-moon-model` 空值 = 跟随默认，命中清单才切（issue #49）；`x-pi-moon-provider` 同名 id 消歧（优先 provider 头 > 当前 provider > 第一个）；`x-pi-moon-thinking` 接受档位名 `off|minimal|low|medium|high|xhigh|max`（大小写 / 空白宽容，兼容老值 `true`→high、`false`/`off`→off），按目标模型公布的档位校验，不在档位里则 stderr 一行忽略日志并保持当前档位（不 400）；`x-pi-moon-search` 暂忽略 |
| `POST /anthropic/v1/files` | 附件上传（multipart，字段 `file`） |
| `DELETE /anthropic/v1/files/{id}` | 删附件 |
| `POST/GET /v1/tools/asr`、`/v1/tools/tts` | 501（语音未接） |
| `POST /api/abort` | 中断：带 `x-pi-moon-session` 只中断该会话在跑的回合；无头中断全部（脚本兜底） |
| `GET /api/skills` | 技能清单：`[{name,description,disable_model_invocation}]`（启动时装载的那份，不暴露路径；`Cache-Control: no-store`）。页面「+」菜单「插入技能」的列表源 |
| `GET /api/sessions/{id}/trace` | 轨迹 JSON：`{session_id,tip_id,next_seq,stats:{turns,steps,tool_calls,errors,duration_ms},nodes:[…]}`，nodes 按发生顺序（`id,parent_id,kind,kind_name,status,label,meta:{},created_at,ended_at,duration_ms,has_message,message_head?`，有 detail 的行另带 `detail/has_more`）。`?detail=<n>` 截断字数，默认 200、`0` = 不下发 detail 字段；只查不建：注册表未命中时按绑定索引盘装兑底（重启后历史轨迹可看），都没有 → 404 `{error:{type,message}}`；`Cache-Control: no-store` |
| `GET /api/sessions/{id}/trace/node/{nid}` | 单节点全文：同上节点形状但 `detail` 不截断（`has_more:false`）；会话或节点不存在 → 404；`Cache-Control: no-store` |
| `DELETE /api/sessions/{id}` | 解绑页面会话（issue #38）：移出注册表 + 索引墓碑，内核文件保留；忙时 409 |
| 其他 | 404 |

- 附件：页面走 `POST /anthropic/v1/files`（multipart，字段 `file`），引用用 `{type:'image'|'document', source:{type:'file', file_id}}`；pi-moon 服务端存内存、在 `/messages` 请求里还原为内核可用的块。
- 语音：`POST /v1/tools/asr|tts`；pi-moon MVP 可回 501（页面按错误提示处理）。
- 历史：页面存 IndexedDB，每轮全量发 `messages`；pi-moon 只取最后一条 user 输入投内核，页面会话即视作独立聊天。

## 构建与嵌入

```
cd web/chat-demo && pnpm install --frozen-lockfile
NODE_ENV=production pnpm exec rspack build -c rspack.config.ts
node scripts/embed-chatpage.mjs
```

产物 `dist/`（文本 + woff2 字体）由 `scripts/embed-chatpage.mjs` 生成 `cmd/pi-moon/webpage_data.mbt`（文本为行字符串常量，二进制 base64）。同步测试校验产物与嵌入物一致。
