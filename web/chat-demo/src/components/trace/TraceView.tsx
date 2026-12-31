import { useEffect, useMemo, useState } from 'react'
import clsx from 'clsx'
import { useTranslate } from '../../i18n/index.js'
import {
  fetchTraceNodeDetail,
  refreshTrace,
  useTraceStore,
  type TraceNode,
} from '../../services/trace.js'
import {
  IconChevronDownOutline14,
  IconChevronRightOutline14,
  IconLoadingOutline16,
  IconSearchOutline16,
} from '../base/icons.js'
import { Markdown } from '../markdown/Markdown.js'
import { TraceTimeline, type TraceSelection } from './TraceTimeline.js'
import styles from './TraceView.module.css'

/**
 * 轨迹记录表（阶段 3 + 3b，视觉与交互对齐 deepseek-harness ui-trajectory）：
 * 扁平 38px 行 = #序号 + 类型徽章（用户/助手/工具/上下文/系统）+ 标题或命令或
 * 「→ 输出摘要」+ 耗时；回合收敛为左侧圆点 + 可折叠段（sticky 段头，结局与
 * 耗时从组内 turn.end 推导——内核不回写 turn.start 容器）；步收敛为组头行。
 * 顶部工具栏 = 记录种类过滤 chips + 搜索（label/detail 子串，含已折叠行，
 * body 命中自动展开）；时间轴拖选聚焦记录表（TraceTimeline）。
 * detail 默认是服务端截断的摘要（200 字），展开时对 has_more 行拉全文接口。
 */

type Badge = 'user' | 'message' | 'tool' | 'context' | 'system' | 'error'
type Family = 'input' | 'message' | 'tool' | 'context' | 'system'

const FAMILY_OF_BADGE: Record<Badge, Family> = {
  user: 'input',
  message: 'message',
  tool: 'tool',
  context: 'context',
  system: 'system',
  error: 'system',
}

const FAMILIES: Family[] = ['input', 'message', 'tool', 'context', 'system']

/** 服务端 kind_name → 行的徽章种类 */
const badgeOf = (node: TraceNode): Badge => {
  switch (node.kind_name) {
    case 'user':
      return 'user'
    case 'llm':
      return 'message'
    case 'tool_call':
    case 'tool_result':
      return 'tool'
    case 'context':
    case 'model':
    case 'extension':
      return 'context'
    case 'error':
      return 'error'
    default:
      return 'system'
  }
}

type Cell = { node: TraceNode; badge: Badge; index: number }

type StepModel = { step: TraceNode; end: TraceNode | null; cells: Cell[] }

type TurnModel = {
  /** turn.start 节点；无容器的散段为 null */
  turn: TraceNode | null
  /** 组内的 turn.end（结局 / 耗时从它推导） */
  end: TraceNode | null
  /** 段首的输入行（user 在 turn.start 之前落盘） */
  head: Cell[]
  steps: StepModel[]
  loose: Cell[]
}

type Ledger = { context: Cell[]; turns: TurnModel[]; trailing: Cell[] }

/** 单遍折叠成 段 → 步 → 行：user 开新段，turn/step 容器收敛为段头/组头 */
const buildLedger = (nodes: TraceNode[]): Ledger => {
  const context: Cell[] = []
  const turns: TurnModel[] = []
  // 回合闭合后到达、排在下一条 user 之前的上下文格（如 model.changed）：先入
  // 待归属缓冲，并入下一个非 steer user 开的段的段首；没有下一段就留在尾部
  // 的「上下文」节（否则会错误地挂在上一段的段尾）。
  let pendingContext: Cell[] = []
  let current: TurnModel | null = null
  let step: StepModel | null = null
  for (const node of nodes) {
    switch (node.kind) {
      case 'turn.start': {
        step = null
        if (current === null || current.turn !== null) {
          current = { turn: null, end: null, head: [], steps: [], loose: [] }
          turns.push(current)
          current.head.push(...pendingContext)
          pendingContext = []
        }
        current.turn = node
        break
      }
      case 'turn.end': {
        step = null
        if (current !== null && current.turn !== null && node.parent_id === current.turn.id) {
          current.end = node
        }
        break
      }
      case 'step.start': {
        step = null
        if (current === null) {
          current = { turn: null, end: null, head: [], steps: [], loose: [] }
          turns.push(current)
        }
        step = { step: node, end: null, cells: [] }
        current.steps.push(step)
        break
      }
      case 'step.end': {
        if (step !== null) {
          step.end = node
        }
        step = null
        break
      }
      case 'user': {
        if (node.meta.queued !== 'steer') {
          // 新输入开新段：user 在 turn.start 之前落盘，缓冲的上下文格与 user
          // 一起放段首（内核顺序 model.changed → user → turn.start）
          if (current !== null && current.turn !== null) {
            step = null
            current = null
          }
          if (current === null) {
            current = { turn: null, end: null, head: [], steps: [], loose: [] }
            turns.push(current)
          }
          current.head.push(...pendingContext)
          pendingContext = []
          current.head.push({ node, badge: 'user', index: 0 })
        } else if (current === null) {
          current = { turn: null, end: null, head: [], steps: [], loose: [] }
          turns.push(current)
          current.loose.push({ node, badge: 'user', index: 0 })
        } else {
          const target = step !== null ? step.cells : current.loose
          target.push({ node, badge: 'user', index: 0 })
        }
        break
      }
      default: {
        const cell: Cell = { node, badge: badgeOf(node), index: 0 }
        if (current === null) {
          // 首回合之前的上下文族（prompt.* / model.*）独立成节；其余防御性散段
          if (cell.badge === 'context') {
            context.push(cell)
          } else {
            current = { turn: null, end: null, head: [], steps: [], loose: [] }
            turns.push(current)
            current.loose.push(cell)
          }
        } else if (cell.badge === 'context' && current.end !== null) {
          // 回合已闭合（下一段还没开）：待归属，并入下一段段首
          pendingContext.push(cell)
        } else if (step !== null) {
          step.cells.push(cell)
        } else {
          current.loose.push(cell)
        }
      }
    }
  }
  // 稳定序号：按完整账本的展开顺序 1..N（过滤只影响可见性，不改变编号）
  let seq = 0
  const number = (cells: Cell[]) => {
    for (const cell of cells) {
      seq += 1
      cell.index = seq
    }
  }
  number(context)
  for (const turn of turns) {
    number(turn.head)
    for (const group of turn.steps) {
      number(group.cells)
    }
    number(turn.loose)
  }
  const trailing = pendingContext
  number(trailing)
  return { context, turns, trailing }
}

/** 搜索命中分类：label 直接命中或 body（detail / message_head / meta）命中 */
const matchKind = (node: TraceNode, q: string): 'label' | 'body' | false => {
  if (!q) {
    return false
  }
  if (node.label.toLowerCase().includes(q) || node.kind.toLowerCase().includes(q)) {
    return 'label'
  }
  const body =
    node.detail?.toLowerCase().includes(q) ||
    node.message_head?.toLowerCase().includes(q) ||
    Object.values(node.meta).some((value) => value.toLowerCase().includes(q))
  return body ? 'body' : false
}

/** 耗时文案：ms → 1.2s → 2m05s（内核 format_duration 的近似口径） */
const formatDuration = (ms: number): string => {
  if (ms < 1000) {
    return `${ms}ms`
  }
  if (ms < 60000) {
    return `${(Math.round(ms / 100) / 10).toFixed(1)}s`
  }
  const minutes = Math.floor(ms / 60000)
  const seconds = Math.floor((ms % 60000) / 1000)
  return `${minutes}m${String(seconds).padStart(2, '0')}s`
}

const BADGE_LABEL_KEY = {
  user: 'badgeUser',
  message: 'badgeAssistant',
  tool: 'badgeTool',
  context: 'traceContext',
  system: 'badgeSystem',
  error: 'badgeError',
} as const

/** 行：#序号 + 徽章 + 标题/命令/「→ 输出摘要」+（有 detail 时）展开箭头 + 耗时 */
const LedgerRow = ({
  cell,
  expanded,
  onToggle,
}: {
  cell: Cell
  expanded: boolean
  onToggle: (node: TraceNode) => void
}) => {
  const t = useTranslate()
  const node = cell.node
  const hasDetail = node.detail !== undefined || node.message_head !== undefined
  const text = node.kind === 'tool.result' ? `→ ${node.label}` : node.label
  return (
    <div className={styles.row} data-badge={cell.badge}>
      <span className={styles.index}>#{cell.index}</span>
      <span className={styles.tagSlot}>
        <span className={clsx(styles.tag, styles[`tag_${cell.badge}`])}>{t(BADGE_LABEL_KEY[cell.badge])}</span>
      </span>
      <span className={styles.text} title={node.label}>
        {text}
      </span>
      {hasDetail ? (
        <button
          type="button"
          className={clsx(styles.icon, styles.chevron)}
          aria-expanded={expanded}
          title={node.has_more ? t('traceShowFull') : undefined}
          onClick={() => onToggle(node)}
        >
          {expanded ? <IconChevronDownOutline14 /> : <IconChevronRightOutline14 />}
        </button>
      ) : null}
      <span className={styles.trailing}>
        <span className={styles.time}>
          {node.duration_ms !== null ? (
            formatDuration(node.duration_ms)
          ) : node.status === 'pending' ? (
            <span className={clsx(styles.pendingIcon)} title={t('tracePending')}>
              <IconLoadingOutline16 />
            </span>
          ) : (
            ''
          )}
        </span>
      </span>
    </div>
  )
}

/** 展开的 detail 正文：llm 文本走 Markdown，其余（工具输出 / 错误 / 提问）走 pre */
const DetailBody = ({
  sessionId,
  node,
  fullDetail,
  loadingFull,
}: {
  sessionId: string
  node: TraceNode
  fullDetail?: string
  loadingFull: boolean
}) => {
  const t = useTranslate()
  const text = node.has_more ? (fullDetail ?? node.detail ?? '') : (node.detail ?? node.message_head ?? '')
  if (node.has_more && fullDetail === undefined) {
    return (
      <div className={styles.body}>
        <pre className={styles.bodyPre}>{text}</pre>
        {loadingFull ? (
          <div className={clsx(styles.loadingFull, styles.pendingIcon)}>
            <IconLoadingOutline16 />
            <span>{t('traceLoadingFull')}</span>
          </div>
        ) : null}
      </div>
    )
  }
  if (node.kind_name === 'llm') {
    return (
      <div className={clsx(styles.body, styles.bodyMarkdown)}>
        <Markdown
          content={text}
          loading={false}
          cacheKey={`${sessionId}:${node.id}:${node.has_more ? 'full' : 'head'}`}
          disableLink
        />
      </div>
    )
  }
  return (
    <div className={styles.body}>
      <pre className={styles.bodyPre}>{text}</pre>
    </div>
  )
}

/** 段头：圆点（结局着色）+ 标题 + 结局/耗时 + 折叠箭头。内核不回写 turn.start
 * 容器：结局与耗时从段内 turn.end 推导，搜索 / 选区过滤时必须随段携带。 */
const TurnHeader = ({
  model,
  open,
  onToggle,
}: {
  model: TurnModel
  open: boolean
  onToggle: () => void
}) => {
  const t = useTranslate()
  const end = model.end
  const status = end?.status ?? 'pending'
  const title = model.turn?.label ?? end?.label ?? t('traceSegment')
  const duration =
    end !== undefined && end !== null && model.turn !== null
      ? formatDuration(end.created_at - model.turn.created_at)
      : null
  return (
    <button
      type="button"
      className={styles.turnHeader}
      aria-expanded={open}
      onClick={onToggle}
    >
      <span className={clsx(styles.turnDot)} data-status={status} />
      <span className={styles.turnTitle}>{title}</span>
      <span className={styles.turnMeta}>
        {duration !== null ? <span className={styles.turnDuration}>{duration}</span> : null}
        {status === 'pending' ? <span className={styles.turnStatus}>{t('tracePending')}</span> : null}
        {status === 'error' ? <span className={clsx(styles.turnStatus, styles.turnStatusError)}>{t('traceStatusFailed')}</span> : null}
        {status === 'aborted' ? <span className={styles.turnStatus}>{t('traceStatusAborted')}</span> : null}
      </span>
      <span className={clsx(styles.icon, styles.chevron)}>
        {open ? <IconChevronDownOutline14 /> : <IconChevronRightOutline14 />}
      </span>
    </button>
  )
}

export const TraceView = ({
  sessionId,
  streaming,
}: {
  sessionId: string
  streaming: boolean
}) => {
  const t = useTranslate()
  const entry = useTraceStore((state) => state.bySession[sessionId])
  const tree = entry?.tree
  const [query, setQuery] = useState('')
  const [expanded, setExpanded] = useState<Record<string, boolean>>({})
  const [fullDetails, setFullDetails] = useState<Record<string, string>>({})
  const [loadingFull, setLoadingFull] = useState<Record<string, boolean>>({})
  const [collapsed, setCollapsed] = useState<Record<string, boolean>>({})
  const [families, setFamilies] = useState<Record<Family, boolean>>({
    input: true,
    message: true,
    tool: true,
    context: true,
    system: true,
  })
  const [selection, setSelection] = useState<TraceSelection | null>(null)

  // 初次进入拉一次；流式期间每秒跟随（只在 tab=trace 时本组件是挂载的）。
  useEffect(() => {
    void refreshTrace(sessionId).catch(() => {})
    if (!streaming) {
      return
    }
    const timer = setInterval(() => {
      void refreshTrace(sessionId).catch(() => {})
    }, 1000)
    return () => clearInterval(timer)
  }, [sessionId, streaming])

  const ledger = useMemo(() => buildLedger(tree?.nodes ?? []), [tree])
  const q = query.trim().toLowerCase()
  const allFamiliesOn = FAMILIES.every((family) => families[family])
  const searchOrSelect = q !== '' || selection !== null
  const filtersActive = searchOrSelect || !allFamiliesOn

  const inRange = (node: TraceNode): boolean =>
    selection === null ||
    (node.created_at <= selection.end && (node.ended_at ?? node.created_at) >= selection.start)
  const familyOn = (badge: Badge): boolean => families[FAMILY_OF_BADGE[badge]]
  const cellVisible = (cell: Cell): boolean => {
    if (!familyOn(cell.badge) || !inRange(cell.node)) {
      return false
    }
    return q === '' || matchKind(cell.node, q) !== false
  }

  // 可见性：过滤激活时段落必须有可见行才出现；搜索 / 选态强制展开段（含已折叠项）
  const visibleTurns = useMemo(
    () =>
      ledger.turns
        .map((model) => ({
          model,
          head: model.head.filter(cellVisible),
          steps: model.steps
            .map((group) => ({ group, cells: group.cells.filter(cellVisible) }))
            .filter(
              (entry) =>
                entry.cells.length > 0 ||
                // 流式中的步（step.start pending、尚无 cells/end）：组头必须可见，
                // 否则最新回合只剩用户行没有「第 1 步 进行中」（5935498 回归 A）
                (entry.group.end === null && entry.group.step.status === 'pending') ||
                (entry.group.end !== null && inRange(entry.group.end) && (q === '' || matchKind(entry.group.end, q) !== false))
            ),
          loose: model.loose.filter(cellVisible),
        }))
        .filter(
          (entry) =>
            !filtersActive ||
            entry.head.length > 0 ||
            entry.steps.length > 0 ||
            entry.loose.length > 0
        ),
    // cellVisible 闭包随过滤状态重建；ledger 结构本身稳定
    [ledger, q, families, selection] // eslint-disable-line react-hooks/exhaustive-deps
  )
  const visibleContext = useMemo(
    () => ledger.context.filter(cellVisible),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [ledger, q, families, selection]
  )
  // 尾部上下文：无下一段可归属的缓冲格（会话末尾换模型后没再发言）
  const visibleTrailing = useMemo(
    () => ledger.trailing.filter(cellVisible),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [ledger, q, families, selection]
  )

  const onToggle = (node: TraceNode) => {
    setExpanded((prev) => ({ ...prev, [node.id]: !prev[node.id] }))
    if (node.has_more && fullDetails[node.id] === undefined && loadingFull[node.id] !== true) {
      setLoadingFull((prev) => ({ ...prev, [node.id]: true }))
      fetchTraceNodeDetail(sessionId, node.id)
        .then((detail) => {
          setFullDetails((prev) => ({ ...prev, [node.id]: detail }))
        })
        .catch(() => {})
        .finally(() => {
          setLoadingFull((prev) => ({ ...prev, [node.id]: false }))
        })
    }
  }

  const renderRow = (cell: Cell) => {
    const node = cell.node
    const isOpen = expanded[node.id] === true || (q !== '' && matchKind(node, q) === 'body')
    const body = isOpen && (node.detail !== undefined || node.message_head !== undefined)
    return (
      <div key={node.id}>
        <LedgerRow cell={cell} expanded={isOpen} onToggle={onToggle} />
        {body ? (
          <DetailBody
            sessionId={sessionId}
            node={node}
            fullDetail={fullDetails[node.id]}
            loadingFull={loadingFull[node.id] === true}
          />
        ) : null}
      </div>
    )
  }

  const chip = (family: Family | 'all', label: string) => {
    const active = family === 'all' ? allFamiliesOn : families[family]
    return (
      <button
        key={family}
        type="button"
        className={clsx(styles.chip, active && styles.chipOn)}
        aria-pressed={active}
        onClick={() => {
          if (family === 'all') {
            setFamilies({ input: true, message: true, tool: true, context: true, system: true })
          } else {
            setFamilies((prev) => ({ ...prev, [family]: !prev[family] }))
          }
        }}
      >
        {label}
      </button>
    )
  }

  return (
    <div className={styles.view}>
      <div className={styles.toolbar} role="toolbar" aria-label={t('traceToolbar')}>
        <div className={styles.chips}>
          {chip('all', t('filterAll'))}
          {chip('input', t('badgeUser'))}
          {chip('message', t('badgeAssistant'))}
          {chip('tool', t('badgeTool'))}
          {chip('context', t('traceContext'))}
          {chip('system', t('badgeSystem'))}
        </div>
        <div className={styles.search}>
          <span className={clsx(styles.icon, styles.searchIcon)}>
            <IconSearchOutline16 />
          </span>
          <input
            className={styles.searchInput}
            type="text"
            value={query}
            placeholder={t('traceSearchPlaceholder')}
            onChange={(event) => setQuery(event.target.value)}
          />
        </div>
      </div>
      <TraceTimeline nodes={tree?.nodes ?? []} selection={selection} onSelectionChange={setSelection} />
      <div className={styles.scroll} role="log" aria-label={t('tabTrace')}>
        {tree === undefined && entry?.status !== 'error' ? (
          <div className={clsx(styles.empty, styles.pendingIcon)}>
            <IconLoadingOutline16 />
          </div>
        ) : entry?.status === 'error' && tree === undefined ? (
          <button type="button" className={styles.retry} onClick={() => void refreshTrace(sessionId).catch(() => {})}>
            {t('traceLoadFailed')}
          </button>
        ) : visibleContext.length === 0 && visibleTurns.length === 0 && visibleTrailing.length === 0 ? (
          <div className={styles.empty}>{q || filtersActive ? t('messageSearchNoResult') : t('traceEmpty')}</div>
        ) : (
          <div className={styles.lane}>
            {visibleContext.length > 0 ? (
              <section>
                <div className={styles.groupRow}>
                  <span className={styles.groupTitle}>{t('traceContext')}</span>
                </div>
                {visibleContext.map(renderRow)}
              </section>
            ) : null}
            {visibleTurns.map(({ model, head, steps, loose }) => {
              const key = model.turn?.id ?? model.head[0]?.node.id ?? `turn-${head[0]?.node.id ?? loose[0]?.node.id}`
              const open =
                collapsed[key] !== true || (searchOrSelect && (head.length + steps.length + loose.length > 0))
              return (
                <section className={clsx(styles.turn, open && styles.turnOpen)} key={key}>
                  <TurnHeader
                    model={model}
                    open={open}
                    onToggle={() => {
                      setCollapsed((prev) => ({ ...prev, [key]: !collapsed[key] }))
                    }}
                  />
                  {open ? (
                    <div className={styles.turnBody}>
                      {head.map(renderRow)}
                      {steps.map(({ group, cells }) => {
                        const stepEnd = group.end
                        const stepDuration =
                          stepEnd !== null ? formatDuration(stepEnd.created_at - group.step.created_at) : null
                        return (
                          <div key={group.step.id}>
                            <div className={styles.groupRow}>
                              <span className={styles.groupTitle}>{group.step.label}</span>
                              <span className={styles.groupDesc}>
                                {stepDuration ??
                                  (group.step.status === 'pending' ? t('tracePending') : '')}
                              </span>
                            </div>
                            {cells.map(renderRow)}
                          </div>
                        )
                      })}
                      {loose.map(renderRow)}
                    </div>
                  ) : null}
                </section>
              )
            })}
            {visibleTrailing.length > 0 ? (
              <section>
                <div className={styles.groupRow}>
                  <span className={styles.groupTitle}>{t('traceContext')}</span>
                </div>
                {visibleTrailing.map(renderRow)}
              </section>
            ) : null}
          </div>
        )}
      </div>
    </div>
  )
}
