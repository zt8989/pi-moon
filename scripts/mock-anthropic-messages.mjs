#!/usr/bin/env node
// Anthropic Messages API 的本地 mock（issue #60）：S1 冒烟与手工录制回放用。
//
// 行为：
//   POST /v1/messages  校验头（x-api-key / anthropic-version / content-type），
//                      把请求体追加写到 --log 文件，然后按「剧本」回 SSE：
//     - 请求里没有 tool_result → 第 1 轮：thinking 块 + text 块 + tool_use(bash) 块，stop_reason=tool_use
//     - 请求里有 tool_result     → 第 2 轮：text 块，stop_reason=end_turn
//     - 请求里 model 以 "refuse" 开头 → 流中 error 事件（overloaded_error）
//   非 /v1/messages 的路径 → 404（Anthropic 错误信封）
//   --status N            一律回 HTTP N + 错误信封（测 401/429/529 的分类）
//   --split              每帧按 7 字节切片、间隔 15ms 写出（测分块跨行）
//   --ping               每帧之后插一个 ping 事件
//   --crlf               行尾用 \r\n（测行尾容忍）
//   --no-stop            不发 message_stop 就关连接（测截断）
// 用法：node mock_anthropic.mjs --port 18471 --log /tmp/pi-moon-mock-anthropic.log [--split|--ping|--crlf|--no-stop|--status 529]
import http from "node:http";
import fs from "node:fs";

const args = process.argv.slice(2);
const opt = (name, def) => {
  const i = args.indexOf("--" + name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : def;
};
const flag = name => args.includes("--" + name);
const port = Number(opt("port", "18471"));
const log = opt("log", "/tmp/pi-moon-mock-anthropic.log");
const status = opt("status", null);
const split = flag("split");
const ping = flag("ping");
const crlf = flag("crlf");
const noStop = flag("no-stop");
const NL = crlf ? "\r\n" : "\n";

function frame(event, obj) {
  return `event: ${event}${NL}data: ${JSON.stringify(obj)}${NL}${NL}`;
}
const PING = frame("ping", { type: "ping" });
const ERROR_BODY = (type, message) => JSON.stringify({ type: "error", error: { type, message }, request_id: "req_mock" });

function errorEnvelope(res, code, type, message) {
  res.writeHead(code, { "content-type": "application/json" });
  res.end(JSON.stringify({ type: "error", error: { type, message }, request_id: "req_mock" }));
}

async function writeChunks(res, text) {
  if (!split) {
    res.write(text);
    return;
  }
  for (let i = 0; i < text.length; i += 7) {
    res.write(text.slice(i, i + 7));
    await new Promise(r => setTimeout(r, 15));
  }
}

const server = http.createServer(async (req, res) => {
  const chunks = [];
  for await (const c of req) chunks.push(c);
  const body = Buffer.concat(chunks).toString("utf8");
  if (req.method !== "POST" || req.url !== "/v1/messages") {
    errorEnvelope(res, 404, "not_found_error", `Invalid URL (${req.method} ${req.url})`);
    return;
  }
  fs.appendFileSync(log, JSON.stringify({
    method: req.method,
    url: req.url,
    headers: { "x-api-key": req.headers["x-api-key"], "anthropic-version": req.headers["anthropic-version"], "content-type": req.headers["content-type"], authorization: req.headers["authorization"] },
    body: body ? JSON.parse(body) : null,
  }) + "\n");
  if (!req.headers["x-api-key"]) {
    errorEnvelope(res, 401, "authentication_error", "missing x-api-key");
    return;
  }
  let parsed = {};
  try { parsed = JSON.parse(body); } catch { errorEnvelope(res, 400, "invalid_request_error", "malformed JSON"); return; }
  if (typeof parsed.max_tokens !== "number") {
    errorEnvelope(res, 400, "invalid_request_error", "max_tokens: Field required");
    return;
  }
  if (status) {
    const code = Number(status);
    const type = code === 401 ? "authentication_error" : code === 429 ? "rate_limit_error" : code === 529 ? "overloaded_error" : code === 404 ? "not_found_error" : code >= 500 ? "api_error" : "invalid_request_error";
    errorEnvelope(res, code, type, `mock ${type}`);
    return;
  }
  res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-cache" });
  const messages = Array.isArray(parsed.messages) ? parsed.messages : [];
  const hasToolResult = messages.some(m => m.role === "user" && Array.isArray(m.content) && m.content.some(b => b.type === "tool_result"));
  const model = parsed.model || "";
  await writeChunks(res, frame("message_start", {
    type: "message_start",
    message: { id: "msg_mock", type: "message", role: "assistant", model, content: [], stop_reason: null, stop_sequence: null,
      usage: { input_tokens: 321, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 1 } },
  }));
  if (ping) await writeChunks(res, PING);
  if (model.startsWith("refuse")) {
    await writeChunks(res, frame("error", { type: "error", error: { type: "overloaded_error", message: "Overloaded" } }));
    res.end();
    return;
  }
  if (!hasToolResult) {
    // 第 1 轮：thinking（含 signature_delta）→ text → tool_use（input_json_delta 分片）
    await writeChunks(res, frame("content_block_start", { type: "content_block_start", index: 0, content_block: { type: "thinking", thinking: "", signature: "" } }));
    await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "thinking_delta", thinking: "先跑一下 " } }));
    await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "thinking_delta", thinking: "echo。" } }));
    await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "signature_delta", signature: "sig_mock" } }));
    await writeChunks(res, frame("content_block_stop", { type: "content_block_stop", index: 0 }));
    await writeChunks(res, frame("content_block_start", { type: "content_block_start", index: 1, content_block: { type: "text", text: "" } }));
    await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 1, delta: { type: "text_delta", text: "我来执行。" } }));
    await writeChunks(res, frame("content_block_stop", { type: "content_block_stop", index: 1 }));
    await writeChunks(res, frame("content_block_start", { type: "content_block_start", index: 2, content_block: { type: "tool_use", id: "toolu_mock_1", name: "bash", input: {} } }));
    for (const piece of ['{"com', 'mand":', ' "echo ', 'hello"}']) {
      await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 2, delta: { type: "input_json_delta", partial_json: piece } }));
    }
    await writeChunks(res, frame("content_block_stop", { type: "content_block_stop", index: 2 }));
    await writeChunks(res, frame("message_delta", { type: "message_delta", delta: { stop_reason: "tool_use", stop_sequence: null },
      usage: { input_tokens: 321, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 42, output_tokens_details: { thinking_tokens: 9 } } }));
  } else {
    // 第 2 轮：看到 tool_result 了 → 文本回答，end_turn
    await writeChunks(res, frame("content_block_start", { type: "content_block_start", index: 0, content_block: { type: "text", text: "" } }));
    await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "输出是 " } }));
    await writeChunks(res, frame("content_block_delta", { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "hello。" } }));
    await writeChunks(res, frame("content_block_stop", { type: "content_block_stop", index: 0 }));
    await writeChunks(res, frame("message_delta", { type: "message_delta", delta: { stop_reason: "end_turn", stop_sequence: null },
      usage: { input_tokens: 410, cache_creation_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 12, output_tokens_details: { thinking_tokens: 0 } } }));
  }
  if (ping) await writeChunks(res, PING);
  if (!noStop) await writeChunks(res, frame("message_stop", { type: "message_stop" }));
  res.end();
});

server.listen(port, "127.0.0.1", () => {
  console.error(`mock anthropic /v1/messages listening on http://127.0.0.1:${port} (log: ${log})`);
});
