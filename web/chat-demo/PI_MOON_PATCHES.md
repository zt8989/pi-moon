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

## 未改动的部分（服务端约定）

服务端路由表（按匹配顺序，见 `cmd/pi-moon/webpage_server.mbt` 的 `web_handle`）：

| 方法与路径 | 行为 |
|---|---|
| `GET/HEAD /chat`、`/chat/`、`/chat/<file>` | 页面静态文件（`webpage.mbt`）：`/chat` 302 到 `/chat/`，产物 200 + 严格 CSP，`static/` 下 immutable 缓存；`/chat/` 下查不到的文件 404 |
| `GET/HEAD /`、`/?...` | 302 → `/chat/`（产物 index.html 用相对路径引资源，不能在根路径直服） |
| `GET /models` | 模型清单（配置里的全部 provider/model + 当前默认） |
| `POST /anthropic/v1/messages` | SSE 流式对话（`x-pi-moon-session` 绑定的内核会话是真相，页面历史不进内核；同会话忙时新消息排队） |
| `POST /anthropic/v1/files` | 附件上传（multipart，字段 `file`） |
| `DELETE /anthropic/v1/files/{id}` | 删附件 |
| `POST/GET /v1/tools/asr`、`/v1/tools/tts` | 501（语音未接） |
| `POST /api/abort` | 中断：带 `x-pi-moon-session` 只中断该会话在跑的回合；无头中断全部（脚本兜底） |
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
