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
  IconCheckOutline16,
  IconChevronDownOutline14,
  IconChevronRightOutline14,
  IconCloseOutline16,
  IconLoadingOutline16,
  IconSearchOutline16,
  IconWarningOutline16,
} from '../base/icons.js'
import { Markdown } from '../markdown/Markdown.js'
import { TraceTimeline } from './TraceTimeline.js'
import styles from './TraceView.module.css'

/**
 * 轨迹记录表（阶段 3）：按发生顺序把节点组织成「回合 → 步 → 事件」的分组列表。
 * 分组沿用内核 `trace_rows` 的四条收口规则（闭合关作用域 / turn.start 清栈 /
 * step.start 先关旧 step / 非 steer 的 user 清整栈），深度最多两级。
 * detail 默认是服务端截断的摘要（200 字），展开时对 has_more 行拉全文接口。
 */

type TraceRow = { node: TraceNode; depth: number }

type TraceGroup =
  | { type: 'turn'; turn: TraceNode; rows: TraceRow[]; end?: TraceNode }
  | { type: 'row'; row: TraceRow }

const isScope = (node: TraceNode) => node.kind === 'turn.start' || node.kind === 'step.start'

/** 与内核 trace_rows 同一套收口规则：先收口再入组 */
const buildGroups = (nodes: TraceNode[]): TraceGroup[] => {
  const groups: TraceGroup[] = []
  const stack: { id: string; kind: string }[] = []
  const turnById = new Map<string, Extract<TraceGroup, { type: 'turn' }>>()
  let current: Extract<TraceGroup, { type: 'turn' }> | null = null
  const closeScope = (id: string | null) => {
    if (!id) {
      return
    }
    const at = stack.findIndex((scope) => scope.id === id)
    if (at >= 0) {
      stack.length = at
    }
  }
  for (const node of nodes) {
    if (node.kind === 'turn.end' || node.kind === 'step.end') {
      closeScope(node.parent_id)
    } else if (node.kind === 'turn.start') {
      stack.length = 0
      current = null
    } else if (node.kind === 'step.start') {
      const at = stack.findIndex((scope) => scope.kind === 'step.start')
      if (at >= 0) {
        stack.length = at
      }
    } else if (node.kind === 'user' && node.meta.queued !== 'steer') {
      stack.length = 0
      current = null
    }
    const depth = stack.length
    if (node.kind === 'turn.start') {
      current = { type: 'turn', turn: node, rows: [] }
      groups.push(current)
      turnById.set(node.id, current)
    } else {
      if (node.kind === 'turn.end' && node.parent_id !== null) {
        // turn.end 收口后深度回落到 0（独立行，与内核缩进一致），
        // 但结局要回填给回合组头：状态 / 耗时由它推导。
        const group = turnById.get(node.parent_id)
        if (group) {
          group.end = node
        }
      }
      if (current && depth >= 1) {
        current.rows.push({ node, depth: depth - 1 })
      } else {
        groups.push({ type: 'row', row: { node, depth } })
      }
    }
    if (isScope(node)) {
      stack.push({ id: node.id, kind: node.kind })
    }
  }
  return groups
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

const StatusIcon = ({ node, status }: { node: TraceNode; status: TraceNode['status'] }) => {
  const t = useTranslate()
  switch (status) {
    case 'ok':
      return (
        <span className={clsx(styles.icon, styles.ok)}>
          <IconCheckOutline16 />
        </span>
      )
    case 'error':
      return (
        <span className={clsx(styles.icon, styles.error)} title={node.detail ?? undefined}>
          <IconWarningOutline16 />
        </span>
      )
    case 'aborted':
      return (
        <span className={clsx(styles.icon, styles.stopped)}>
          <IconCloseOutline16 />
        </span>
      )
    default:
      return (
        <span className={clsx(styles.icon, styles.pendingIcon)} title={t('tracePending')}>
          <IconLoadingOutline16 />
        </span>
      )
  }
}

/** 单行：状态图标 + label + kind 片 + 耗时 +（有 detail 时）展开箭头。
 * turn 组头传 derivedStatus/derivedDuration：内核不回写 turn.start 容器的状态
 * （只有 turn.end 子节点带结局），展示层从子节点推导，否则已收工的回合永远转圈。 */
const TraceLine = ({
  node,
  expanded,
  onToggle,
  derivedStatus,
  derivedDuration,
}: {
  node: TraceNode
  expanded: boolean
  onToggle: (node: TraceNode) => void
  derivedStatus?: TraceNode['status']
  derivedDuration?: string
}) => {
  const t = useTranslate()
  const status = derivedStatus ?? node.status
  const hasDetail = node.detail !== undefined || node.message_head !== undefined
  const duration =
    derivedDuration ??
    (node.duration_ms !== null
      ? formatDuration(node.duration_ms)
      : status === 'pending'
        ? t('tracePending')
        : null)
  return (
    <div className={clsx(styles.line, node.kind_name === 'turn' && styles.lineTurn)}>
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
      ) : (
        <span className={styles.icon} />
      )}
      <StatusIcon node={node} status={status} />
      <span className={styles.label} title={node.label}>
        {node.label}
      </span>
      <span className={styles.kind}>{node.kind}</span>
      {duration !== null ? <span className={styles.duration}>{duration}</span> : null}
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

const depthClass = (depth: number): string | undefined =>
  depth <= 0 ? undefined : depth === 1 ? styles.depth1 : styles.depth2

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

  const nodes = useMemo(() => tree?.nodes ?? [], [tree])
  const q = query.trim().toLowerCase()

  const groups = useMemo(() => {
    const all = buildGroups(nodes)
    if (!q) {
      return all
    }
    // 搜索含已折叠项：detail / message_head / meta 命中的行保留（body 命中的行自动展开）
    const filtered: TraceGroup[] = []
    for (const group of all) {
      if (group.type === 'row') {
        if (matchKind(group.row.node, q)) {
          filtered.push(group)
        }
        continue
      }
      const rows = group.rows.filter((row) => matchKind(row.node, q))
      if (matchKind(group.turn, q) || rows.length > 0) {
        filtered.push({ type: 'turn', turn: group.turn, rows, end: group.end })
      }
    }
    return filtered
  }, [nodes, q])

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

  const renderRow = (row: TraceRow) => {
    const node = row.node
    const hit = matchKind(node, q)
    const isOpen = expanded[node.id] === true || hit === 'body'
    const body = isOpen && (node.detail !== undefined || node.message_head !== undefined)
    return (
      <div key={node.id} className={depthClass(row.depth)}>
        <TraceLine node={node} expanded={isOpen} onToggle={onToggle} />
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

  const renderGroup = (group: TraceGroup, index: number) => {
    if (group.type === 'row') {
      // 上下文族（prompt.* / model.*）连续出现时给一条「上下文」分隔说明
      const node = group.row.node
      const isContext = node.kind_name === 'context' || node.kind_name === 'model'
      const previous = index > 0 ? groups[index - 1] : undefined
      const previousIsContext =
        previous !== undefined &&
        (previous.type === 'row'
          ? previous.row.node.kind_name === 'context' || previous.row.node.kind_name === 'model'
          : false)
      return (
        <div key={node.id}>
          {isContext && !previousIsContext ? <div className={styles.contextMark}>{t('traceContext')}</div> : null}
          {renderRow(group.row)}
        </div>
      )
    }
    return (
      <div key={group.turn.id} className={styles.turnGroup}>
        {/* 内核不回写 turn.start 容器：结局与耗时从组的 turn.end 推导 */}
        <TraceLine
          node={group.turn}
          expanded={false}
          onToggle={onToggle}
          derivedStatus={group.end?.status}
          derivedDuration={
            group.end ? formatDuration(group.end.created_at - group.turn.created_at) : undefined
          }
        />
        {group.rows.map(renderRow)}
      </div>
    )
  }

  return (
    <div className={styles.view}>
      <div className={styles.toolbar}>
        <div className={styles.searchRow}>
          <span className={clsx(styles.icon, styles.searchIcon)}>
            <IconSearchOutline16 />
          </span>
          <input
            className={styles.search}
            type="text"
            value={query}
            placeholder={t('traceSearchPlaceholder')}
            onChange={(event) => setQuery(event.target.value)}
          />
        </div>
        <TraceTimeline nodes={nodes} />
      </div>
      <div className={styles.scroll} role="log" aria-label={t('tabTrace')}>
        {tree === undefined && entry?.status !== 'error' ? (
          <div className={clsx(styles.empty, styles.pendingIcon)}>
            <IconLoadingOutline16 />
          </div>
        ) : entry?.status === 'error' && tree === undefined ? (
          <button type="button" className={styles.retry} onClick={() => void refreshTrace(sessionId).catch(() => {})}>
            {t('traceLoadFailed')}
          </button>
        ) : groups.length === 0 ? (
          <div className={styles.empty}>{q ? t('messageSearchNoResult') : t('traceEmpty')}</div>
        ) : (
          <div className={styles.list}>{groups.map(renderGroup)}</div>
        )}
      </div>
    </div>
  )
}
