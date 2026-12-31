// 把 web/chat-demo/dist 构建产物嵌成 MoonBit 源码常量：
//   web/chat-demo/dist/** → cmd/pi-moon/webpage_data.mbt（webpage_files）
//
// 文本文件（html/js/css/LICENSE）按行嵌成 `#|` 字符串；二进制（woff/woff2/ttf）嵌
// base64 常量。运行时 web_page_files() 还原成 文件名 → 内容 映射。
//
// 为什么生成器 + 同步测试：dist 是构建产物，手抄必漂移。moon test 里的
// webpage_sync 测试在嵌入物与 dist 不一致时红。
//
// 为什么每个文件的字符串先放进 let 绑定：MoonBit 对「不在 let 绑定里直接使用的
// 多行字符串」报 0027 deprecated_syntax（数组字面量里嵌套也算），对「单个字符串
// 字面量段 ≥65535 个 UTF-16 单元」报 0033 text_segment_exceed。dist 里的压缩
// JS/CSS 单行可达几十万字符，直接按老格式（多行字符串塞进数组字面量）会让
// cmd/pi-moon 每次重编都重放 10MB 诊断。所以本生成器：
//   1. 每个文件的内容先切成 ≤ CHUNK 字符的块（不劈开 UTF-16 代理对），
//      每块一个 `#|`（文本）或普通字符串（base64）let 绑定；
//   2. 多块时再生成一个拼接绑定 `let webpage_text_i = c0 + c1 + …`；
//   3. 数组字面量里只放绑定名。字符串内容与老格式逐字节一致。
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

// 单个字符串字面量段的字符上限。moonc 的 0033 阈值是 65535（UTF-16 单元，实测
// 65534 不告警、65535 告警，按字符数而非字节数计）；这里再留 4 倍余量，同时也
// 兜住「按字节计数」的最坏解释（CJK 每字符最多 3 字节，16384×3 < 65535）。
const CHUNK = 16384;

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

// 把字符串切成 ≤CHUNK 字符的块；不在代理对中间下刀（高低代理劈开会产生孤代理）。
function chunkString(s) {
  if (s.length === 0) return [];
  const chunks = [];
  let i = 0;
  while (i < s.length) {
    let end = Math.min(i + CHUNK, s.length);
    if (end < s.length) {
      const prev = s.charCodeAt(end - 1);
      if (prev >= 0xd800 && prev <= 0xdbff) end -= 1; // 高代理落在块尾 → 回退一刀
      if (end === i) end = i + 1; // 孤代理兜底：保进度
    }
    chunks.push(s.slice(i, end));
    i = end;
  }
  return chunks;
}

// 多行字符串块：首行跟在 `= ` 后，后续行缩进两格。多行字符串按行以 "\n" 连接。
function multilineBinding(id, chunk, comment) {
  const lines = [`///|`, `/// ${comment}`, `let ${id} : String = `];
  for (const l of chunk.split("\n")) lines.push(`  #|${l}`);
  return lines.join("\n");
}

// 普通单行字符串绑定（base64 字母表无转义字符，直接放引号里）。
function literalBinding(id, chunk, comment) {
  return `///|\n/// ${comment}\nlet ${id} : String = "${chunk}"`;
}

// 一个文件（文本或二进制）的全部绑定；返回 { defs, valueId }。
function emitFile(kind, idx, name, content, asMultiline) {
  const label = `${kind} ${idx} = ${name}`;
  const chunks = chunkString(content);
  if (chunks.length === 0) {
    // 空内容（如整文件只有空行的文本）：一个空串绑定，还原行为与老格式一致。
    return { defs: literalBinding(kind + "_" + idx, "", label), valueId: `${kind}_${idx}` };
  }
  if (chunks.length === 1) {
    const def = asMultiline
      ? multilineBinding(`${kind}_${idx}`, chunks[0], label)
      : literalBinding(`${kind}_${idx}`, chunks[0], label);
    return { defs: def, valueId: `${kind}_${idx}` };
  }
  const defs = [];
  const ids = [];
  for (let c = 0; c < chunks.length; c++) {
    const id = `${kind}_${idx}_c${c}`;
    ids.push(id);
    const comment = `${label}（块 ${c + 1}/${chunks.length}）`;
    defs.push(asMultiline ? multilineBinding(id, chunks[c], comment) : literalBinding(id, chunks[c], comment));
  }
  defs.push(`///|\n/// ${label}\nlet ${kind}_${idx} : String = ${ids.join(" + ")}`);
  return { defs: defs.join("\n\n"), valueId: `${kind}_${idx}` };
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

const textDefs = [];
const textRefs = [];
const binDefs = [];
const binRefs = [];
let textIdx = 0;
let binIdx = 0;
for (const rel of files) {
  const data = readFileSync(join(DIST, rel));
  if (isText(rel)) {
    const lines = data.toString("utf8").replace(/\r$/gm, "").split("\n");
    // 末尾换行去掉最后一个空行
    while (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
    const { defs, valueId } = emitFile("webpage_text", textIdx++, rel, lines.join("\n"), true);
    textDefs.push(defs);
    textRefs.push(`  ("${rel}", [${valueId}]),`);
  } else {
    const { defs, valueId } = emitFile("webpage_binary", binIdx++, rel, data.toString("base64"), false);
    binDefs.push(defs);
    binRefs.push(`  ("${rel}", ${valueId}),`);
  }
}

const output = `// 由 scripts/embed-chatpage.mjs 从 web/chat-demo/dist 生成，不要手改。
//
// 改页面：改 web/chat-demo/src（补丁清单见 web/chat-demo/PI_MOON_PATCHES.md）
// → 重新构建 → 跑 \`node scripts/embed-chatpage.mjs\` → 提交两份。
// moon test 里的 webpage_sync 测试兜底。
//
// 布局：每个文件的字符串先进 let 绑定（0027 只豁免 let 绑定里的多行字符串），
// 超长内容按 ≤${CHUNK} 字符切块再拼接（0033 限制单个字面量段 <65535 字符）；
// 数组字面量里只放绑定名。字符串内容与 dist 逐字节一致。

${textDefs.join("\n\n")}

///|
/// 文本产物：文件名 → 行内容（还原时用 "\\n" 连接）。
let webpage_text : Array[(String, Array[String])] = [
${textRefs.join("\n")}
]

${binDefs.join("\n\n")}

///|
/// 二进制产物（字体等）：文件名 → base64。
let webpage_binary : Array[(String, String)] = [
${binRefs.join("\n")}
]
`;

writeFileSync(OUT, output);
console.log(
  `wrote ${relative(ROOT, OUT)} (${files.length} files: ${textIdx} text, ${binIdx} binary)`,
);
