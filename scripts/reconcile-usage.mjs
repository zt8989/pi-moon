#!/usr/bin/env node
// 真调用对账冒烟（#77 验收第三条）。
//
// 用法：
//   node scripts/reconcile-usage.mjs --model <provider/model> [--agent <name>]
//        [--ledger <path>] [--min-calls N] -- <pi-moon 参数…>
//
// 例：
//   node scripts/reconcile-usage.mjs --model magpie/zai/glm-5.3-flash -- \
//     --no-session -P magpie -m zai/glm-5.3-flash -p "请先用 read 工具读取 README.md 的前 3 行（不要读整个文件），然后只回复 OK"
//
// 做的事：记 t0 → 跑 pi-moon（收 stderr）→ 记 t1 → 抓末行行 1 / 行 2 的 token
// 数 → 读 magpie 台账 usage.jsonl 里时间窗内 req==model 的行 → 逐字段断言
// Σ台账 == 末行（误差 0），任一不等 exit 1。
//
// 注意：--model 是台账的 `req` 字段值（上游路由，如 `group/auto-glm-5-3-flash`
// 或 `zai/glm-5.3-flash`），不一定等于 pi-moon `-m` 的模型 id（路由组入口 id）。
// 先跑一次再从台账窗口行里确认 req 实际值。
//
// 运行纪律：窗口内不得有其它 pi-moon 实例跑同一模型（台账按 req 过滤，
// 分辨不出两个进程）；对账命令带 --no-session 保证基线为 0。
//
// Node >= 18，零依赖。

import { spawn } from 'node:child_process'
import { readFileSync, existsSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

function parseArgs(argv) {
  const opts = {
    model: null,
    agent: null,
    ledger: join(homedir(), '.config', 'magpie', 'usage.jsonl'),
    minCalls: 2,
    piArgs: [],
  }
  let i = 0
  let seenDashDash = false
  for (; i < argv.length; i++) {
    const a = argv[i]
    if (seenDashDash) { opts.piArgs.push(a); continue }
    if (a === '--') { seenDashDash = true; continue }
    if (a === '--model') { opts.model = argv[++i]; continue }
    if (a === '--agent') { opts.agent = argv[++i]; continue }
    if (a === '--ledger') { opts.ledger = argv[++i]; continue }
    if (a === '--min-calls') { opts.minCalls = Number(argv[++i]); continue }
    // 未知参数原样透传给 pi-moon。
    opts.piArgs.push(a)
  }
  if (!opts.model) {
    console.error('缺少 --model <provider/model>')
    process.exit(2)
  }
  return opts
}

function runPi(args) {
  return new Promise((resolve, reject) => {
    const t0 = new Date(Date.now() - 2000) // 提前 2s，吃掉时钟偏差
    const child = spawn(process.platform === 'win32'
      ? '_build/native/debug/build/cmd/pi-moon/pi-moon.exe'
      : '_build/native/debug/build/cmd/pi-moon/pi-moon',
      args, { stdio: ['ignore', 'pipe', 'pipe'] })
    let stderr = ''
    child.stderr.on('data', d => { stderr += d })
    child.on('error', reject)
    child.on('close', code => {
      const t1 = new Date(Date.now() + 2000) // 之后 2s
      resolve({ t0, t1, code, stderr })
    })
  })
}

// 行 1：tokens: N in(+ (+R cache))(+ (+C cache写)) / M out(+ cost: X)
const LINE1_RE = /tokens: (\d+) in(?: \(\+(\d+) cache\))?(?: \(\+(\d+) cache写\))? \/ (\d+) out(?:\s+cost: ([0-9.eE+-]+))?/
const THINK_RE = /（思考 (\d+)）/
const CACHE_WRITE_RE = /\(\+(\d+) cache写\)/

function parseReport(stderr) {
  const lines = stderr.split(/\r?\n/).filter(l => l.includes('tokens:'))
  if (lines.length === 0) return null
  const line1 = lines[lines.length - 1] // 最后一处 tokens 行（行 1）
  const m = LINE1_RE.exec(line1)
  if (!m) return null
  const report = {
    line1,
    in: Number(m[1]),
    cacheRead: m[2] ? Number(m[2]) : 0,
    cacheWrite: m[3] ? Number(m[3]) : 0,
    out: Number(m[4]),
    cost: m[5] ?? null,
    reasoning: 0,
    cacheWriteLine2: 0,
  }
  const line2 = stderr.split(/\r?\n/).find(l => l.includes('本次'))
  if (line2) {
    const t = THINK_RE.exec(line2)
    if (t) report.reasoning = Number(t[1])
    const cw = CACHE_WRITE_RE.exec(line2)
    if (cw) report.cacheWriteLine2 = Number(cw[1])
  }
  return report
}

function readLedger(path, { t0, t1 }, model, agent) {
  if (!existsSync(path)) return []
  const rows = []
  for (const line of readFileSync(path, 'utf8').split(/\r?\n/)) {
    if (!line.trim()) continue
    let row
    try { row = JSON.parse(line) } catch { continue }
    if (row.req !== model) continue
    if (agent && row.agent !== agent) continue
    const t = new Date(row.t)
    if (!(t >= t0 && t <= t1)) continue
    rows.push(row)
  }
  return rows
}

const opts = parseArgs(process.argv.slice(2))
console.error(`[reconcile] model=${opts.model} ledger=${opts.ledger}`)
const { t0, t1, code, stderr } = await runPi(opts.piArgs)
if (code !== 0) {
  console.error(`[reconcile] pi-moon 退出码 ${code}\n${stderr}`)
  process.exit(1)
}
const report = parseReport(stderr)
if (!report) {
  console.error(`[reconcile] 末行解析失败：\n${stderr}`)
  process.exit(1)
}
const rows = readLedger(opts.ledger, { t0, t1 }, opts.model, opts.agent)
const sum = key => rows.reduce((acc, r) => acc + (Number(r[key]) || 0), 0)
const ledger = {
  in: sum('in'),
  cache_read: sum('cache_read'),
  cache_write: sum('cache_write'),
  out: sum('out'),
  reasoning: sum('reasoning'),
  rows: rows.length,
}

const checks = [
  ['Σ台账.in == 行1 in', ledger.in, report.in],
  ['Σ台账.cache_read == (+N cache)', ledger.cache_read, report.cacheRead],
  ['Σ台账.cache_write == cache写', ledger.cache_write, report.cacheWrite],
  ['Σ台账.out == 行1 out', ledger.out, report.out],
  ['Σ台账.reasoning == 思考', ledger.reasoning, report.reasoning],
]
let ok = ledger.rows >= opts.minCalls
console.error(`[reconcile] 台账行数 ${ledger.rows}（要求 >= ${opts.minCalls}）`)
console.error(`[reconcile] 行1: ${report.line1.trim()}`)
for (const [name, got, want] of checks) {
  const pass = got === want
  ok = ok && pass
  console.error(`[reconcile] ${pass ? 'OK  ' : 'FAIL'} ${name}: 台账 ${got} vs 末行 ${want}`)
}
process.exit(ok ? 0 : 1)
