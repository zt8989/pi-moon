#!/usr/bin/env node
// 透明录制代理（docs/plans/go-full-migration.md §3.1 阶段 0 工作项 4）。
// pi-moon 把 provider 的 baseUrl 指向本代理；本代理把每个请求原样转发给
// --upstream（真上游或 scripts/mock-anthropic-messages.mjs 一类 mock），同时
// 把请求头 / 请求体 / 原始响应字节（含写块边界与时间戳）落盘，供 Go 测试
// 逐字节回放（§3.2）。
//
//   node scripts/record-golden.mjs --port 18472 \
//     --upstream http://127.0.0.1:18471 \
//     --out testdata/golden/provider/anthropic-basic \
//     --commit <pi-moon 提交号> --model <模型id> --args "<pi-moon 旗标>" \
//     [--meta extra.json]
//
// 每个收到的请求写入 <out>/round-<n>/：
//   request.json           规范化请求体（2 空格缩进；JSON.parse 保序，键序 = 二进制发出的键序）
//   request.raw            仅当请求体不是 JSON 时
//   request.headers.json   二进制发出的头（去掉 host / content-length / connection，这三个是代理改写的）
//   response.headers.json  上游响应状态码 + 头
//   response.sse           原始响应字节（逐字节等于二进制收到的字节）
//   response.chunks.jsonl  写块账本 {i, t_rel_ms, bytes}（分块边界与时间戳）
// manifest.json 在监听开始与每轮结束时增量重写（中途崩溃不丢已录轮次）。
import http from "node:http";
import fs from "node:fs";
import path from "node:path";

const args = process.argv.slice(2);
const opt = (name, def) => {
  const i = args.indexOf("--" + name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : def;
};
const port = Number(opt("port", "18472"));
const upstreamUrl = opt("upstream");
const outDir = opt("out");
const commit = opt("commit", "");
const model = opt("model", "");
const binArgs = opt("args", "");
const metaFile = opt("meta");
if (!upstreamUrl || !outDir) {
  console.error("usage: record-golden.mjs --port N --upstream URL --out DIR [--commit SHA] [--model M] [--args S] [--meta FILE]");
  process.exit(2);
}
const upstream = new URL(upstreamUrl);

const manifest = {
  recorded_at: new Date().toISOString(),
  recorder: "scripts/record-golden.mjs",
  node: process.version,
  upstream: upstreamUrl,
  binary: {},
  model: "",
  args: "",
  rounds: 0,
};
if (metaFile) Object.assign(manifest, JSON.parse(fs.readFileSync(metaFile, "utf8")));
if (commit) manifest.binary.commit = commit;
if (model) manifest.model = model;
if (binArgs) manifest.args = binArgs;

function writeManifest() {
  fs.mkdirSync(outDir, { recursive: true });
  fs.writeFileSync(path.join(outDir, "manifest.json"), JSON.stringify(manifest, null, 2) + "\n");
}

let round = 0;

const server = http.createServer(async (req, res) => {
  const reqChunks = [];
  for await (const c of req) reqChunks.push(c);
  const reqBody = Buffer.concat(reqChunks);

  round += 1;
  const dir = path.join(outDir, `round-${round}`);
  fs.mkdirSync(dir, { recursive: true });

  const text = reqBody.toString("utf8");
  let normalized = null;
  try { normalized = JSON.stringify(JSON.parse(text), null, 2) + "\n"; } catch { normalized = null; }
  if (normalized !== null) {
    fs.writeFileSync(path.join(dir, "request.json"), normalized);
  } else if (reqBody.length) {
    fs.writeFileSync(path.join(dir, "request.raw"), reqBody);
  }

  const headers = {};
  for (const [k, v] of Object.entries(req.headers)) {
    if (k === "host" || k === "content-length" || k === "connection") continue;
    headers[k] = Array.isArray(v) ? v.join(", ") : String(v);
  }
  fs.writeFileSync(path.join(dir, "request.headers.json"), JSON.stringify(headers, null, 2) + "\n");

  const fwdHeaders = { ...req.headers, host: upstream.host };
  delete fwdHeaders.connection;
  const upReq = http.request(
    {
      protocol: upstream.protocol,
      hostname: upstream.hostname,
      port: upstream.port || (upstream.protocol === "https:" ? 443 : 80),
      method: req.method,
      path: req.url,
      headers: fwdHeaders,
    },
    (upRes) => {
      fs.writeFileSync(
        path.join(dir, "response.headers.json"),
        JSON.stringify({ status: upRes.statusCode, headers: upRes.headers }, null, 2) + "\n",
      );
      res.writeHead(upRes.statusCode, upRes.headers);
      const sse = [];
      const journal = [];
      const t0 = Date.now();
      let i = 0;
      let finished = false;
      // 客户端中途断连（idle 超时 / abort 用例里二进制先走）也要落盘已收字节，
      // 否则 response.sse 永远等不到 upstream end。
      const finalize = (reason) => {
        if (finished) return;
        finished = true;
        const body = Buffer.concat(sse);
        fs.writeFileSync(path.join(dir, "response.sse"), body);
        if (reason !== "upstream-end") {
          fs.writeFileSync(
            path.join(dir, "client-close.json"),
            JSON.stringify({ reason, chunks: i, t_rel_ms: Date.now() - t0, bytes_so_far: body.length }, null, 2) + "\n",
          );
        }
        manifest.rounds = round;
        writeManifest();
        console.error(`[record] round-${round} ${req.method} ${req.url} -> ${upRes.statusCode} (${body.length} bytes, ${reason})`);
      };
      upRes.on("data", (chunk) => {
        sse.push(chunk);
        journal.push(JSON.stringify({ i, t_rel_ms: Date.now() - t0, bytes: chunk.length }));
        fs.writeFileSync(path.join(dir, "response.chunks.jsonl"), journal.join("\n") + "\n");
        i += 1;
        res.write(chunk);
      });
      upRes.on("end", () => {
        finalize("upstream-end");
        res.end();
      });
      res.on("close", () => finalize("client-close"));
    },
  );
  upReq.on("error", (e) => {
    console.error(`[record] upstream error: ${e.message}`);
    res.writeHead(502, { "content-type": "text/plain" });
    res.end("record-golden: upstream failed");
  });
  upReq.end(reqBody);
});

server.listen(port, "127.0.0.1", () => {
  writeManifest();
  console.error(`record-golden listening on http://127.0.0.1:${port} -> ${upstreamUrl}, out: ${outDir}`);
});
