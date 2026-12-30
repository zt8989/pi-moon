// 把 web/chat-demo/dist 构建产物嵌成 MoonBit 源码常量：
//   web/chat-demo/dist/** → cmd/pi-moon/webpage_data.mbt（webpage_files）
//
// 文本文件（html/js/css/LICENSE）按行嵌成 `#|` 字符串；二进制（woff/woff2/ttf）嵌
// base64 常量。运行时 web_page_files() 还原成 文件名 → 内容 映射。
//
// 为什么生成器 + 同步测试：dist 是构建产物，手抄必漂移。moon test 里的
// webpage_sync 测试在嵌入物与 dist 不一致时红。
//
// 用法：cd web/chat-demo && pnpm install && NODE_ENV=production pnpm exec rspack build
//       然后 node scripts/embed-chatpage.mjs（在本仓库根执行）。

import { readFileSync, writeFileSync, readdirSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";

// URL.pathname 在 Windows 下得到 "/C:/…"，existsSync 恒 false；必须转成本地路径。
const ROOT = fileURLToPath(new URL("..", import.meta.url));
const DIST = join(ROOT, "web/chat-demo/dist");
const OUT = join(ROOT, "cmd/pi-moon/webpage_data.mbt");

// dist 下全部文件（相对路径用 / 分隔）
function walk(dir) {
  const out = [];
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) out.push(...walk(p));
    else out.push(p);
  }
  return out;
}

const files = walk(DIST).map((p) => relative(DIST, p).split("\\").join("/")).sort();
if (!files.includes("index.html")) {
  console.error("dist/index.html 不存在：先在 web/chat-demo 下构建");
  process.exit(1);
}

const TEXT_EXT = new Set([".html", ".js", ".css", ".svg", ".txt"]);
const isText = (name) => {
  if (name === "LICENSE") return true;
  const dot = name.lastIndexOf(".");
  return dot >= 0 && TEXT_EXT.has(name.slice(dot));
};

let textEntries = [];
let binEntries = [];
for (const rel of files) {
  const data = readFileSync(join(DIST, rel));
  if (isText(rel)) {
    const lines = data.toString("utf8").replace(/\r$/gm, "").split("\n");
    // 末尾换行去掉最后一个空行
    while (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
    textEntries.push(
      `  ("${rel}", [\n${lines.map((l) => `    #|${l}`).join("\n")}\n  ],),`
    );
  } else {
    binEntries.push(`  ("${rel}", "${data.toString("base64")}"),`);
  }
}

const output = `// 由 scripts/embed-chatpage.mjs 从 web/chat-demo/dist 生成，不要手改。
//
// 改页面：改 web/chat-demo/src（补丁清单见 web/chat-demo/PI_MOON_PATCHES.md）
// → 重新构建 → 跑 \`node scripts/embed-chatpage.mjs\` → 提交两份。
// moon test 里的 webpage_sync 测试兜底。

///|
/// 文本产物：文件名 → 行内容（还原时用 "\\n" 连接）。
let webpage_text : Array[(String, Array[String])] = [
${textEntries.join("\n")}
]

///|
/// 二进制产物（字体等）：文件名 → base64。
let webpage_binary : Array[(String, String)] = [
${binEntries.join("\n")}
]
`;

writeFileSync(OUT, output);
console.log(
  `wrote ${relative(ROOT, OUT)} (${files.length} files: ${textEntries.length} text, ${binEntries.length} binary)`,
);
