import { useMemo, useRef, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import type { TraceNode } from '../../services/trace.js'
import styles from './TraceTimeline.module.css'

/**
 * Overview 时间轴（3b，视觉对齐 deepseek-harness ui-trajectory）：
 * 44px 标签列 + 输入 / 模型 / 工具 三条彩色条带，按 created_at/ended_at
 * 归一化到本会话首尾；回合边界竖线；拖选聚焦（选区经 onSelect 交给记录表，
 * 选区外压暗）、右键或单击清除；pending 只画开始刻度，不虚构耗时。
 */
export type TraceSelection = { start: number; end: number }

type Span = {
  lane: 0 | 1 | 2
  kind: 'input' | 'context' | 'message' | 'tool'
  error: boolean
  startAt: number
  endAt: number
}

const buildSpans = (nodes: TraceNode[]): { spans: Span[]; boundaries: number[] } => {
  const spans: Span[] = []
  const boundaries: number[] = []
  // tool.call → tool.result 配对（result.parent_id === call.id）：条带覆盖
  // 调用起点到结果落点；配不上的（无结果 / 孤立结果）画开始刻度。
  const callIds = new Set<string>()
  for (const node of nodes) {
    if (node.kind === 'tool.call') {
      callIds.add(node.id)
    }
  }
  for (const node of nodes) {
    const isError = node.status === 'error'
    const endAt = node.ended_at ?? node.created_at
    if (node.kind === 'turn.start') {
      boundaries.push(node.created_at)
    }
    if (node.kind_name === 'user') {
      spans.push({ lane: 0, kind: 'input', error: false, startAt: node.created_at, endAt })
    } else if (
      node.kind_name === 'context' ||
      node.kind_name === 'model' ||
      node.kind_name === 'extension' ||
      node.kind === 'compact' ||
      node.kind === 'stop'
    ) {
      spans.push({ lane: 0, kind: 'context', error: isError, startAt: node.created_at, endAt })
    } else if (node.kind === 'llm.result' || node.kind === 'error') {
      spans.push({ lane: 1, kind: 'message', error: node.kind === 'error' || isError, startAt: node.created_at, endAt })
    } else if (node.kind === 'step.start' && node.status === 'pending') {
      // 流式中的步：模型道画起点刻度，不虚构耗时（与 pending 只画开始刻度同口径）
      spans.push({ lane: 1, kind: 'message', error: false, startAt: node.created_at, endAt: node.created_at })
    } else if (node.kind === 'tool.call') {
      const result = node.id !== null ? nodes.find((n) => n.kind === 'tool.result' && n.parent_id === node.id) : undefined
      spans.push({ lane: 2, kind: 'tool', error: isError, startAt: node.created_at, endAt: result?.created_at ?? endAt })
    } else if (node.kind === 'tool.result') {
      if (node.parent_id === null || !callIds.has(node.parent_id)) {
        spans.push({ lane: 2, kind: 'tool', error: isError, startAt: node.created_at, endAt: node.created_at })
      }
    }
  }
  return { spans, boundaries }
}

const laneOf = (kind: Span['kind']): 0 | 1 | 2 =>
  kind === 'input' || kind === 'context' ? 0 : kind === 'message' ? 1 : 2

export const TraceTimeline = ({
  nodes,
  selection,
  onSelectionChange,
}: {
  nodes: TraceNode[]
  selection: TraceSelection | null
  onSelectionChange: (selection: TraceSelection | null) => void
}) => {
  const t = useTranslate()
  const trackRef = useRef<HTMLDivElement>(null)
  const dragStart = useRef<number | null>(null)
  const [dragRange, setDragRange] = useState<TraceSelection | null>(null)

  const { spans, boundaries } = useMemo(() => buildSpans(nodes), [nodes])
  const range = useMemo(() => {
    let from = Number.POSITIVE_INFINITY
    let to = Number.NEGATIVE_INFINITY
    for (const node of nodes) {
      from = Math.min(from, node.created_at)
      to = Math.max(to, node.ended_at ?? node.created_at)
    }
    if (!Number.isFinite(from) || to <= from) {
      return { from, to: from + 1 }
    }
    return { from, to }
  }, [nodes])

  if (spans.length === 0 && boundaries.length === 0) {
    return null
  }
  const pct = (timestamp: number) => {
    const ratio = (timestamp - range.from) / (range.to - range.from)
    return Math.min(100, Math.max(0, ratio * 100))
  }
  const timeAt = (clientX: number): number => {
    const track = trackRef.current
    if (track === null) {
      return range.from
    }
    const rect = track.getBoundingClientRect()
    const ratio = Math.min(1, Math.max(0, (clientX - rect.left) / rect.width))
    return range.from + ratio * (range.to - range.from)
  }

  const preview = dragRange ?? selection

  return (
    <div className={styles.root}>
      <div className={styles.plot} title={t('timelineHint')}>
        <div className={styles.labels} aria-hidden="true">
          <span>{t('timelineInput')}</span>
          <span>{t('timelineModel')}</span>
          <span>{t('timelineTool')}</span>
        </div>
        <div
          ref={trackRef}
          className={styles.track}
          data-dragging={dragRange !== null || undefined}
          tabIndex={0}
          role="img"
          aria-label={t('traceTimeline')}
          onPointerDown={(event) => {
            event.currentTarget.setPointerCapture(event.pointerId)
            dragStart.current = timeAt(event.clientX)
          }}
          onPointerMove={(event) => {
            if (dragStart.current === null) {
              return
            }
            const current = timeAt(event.clientX)
            const start = dragStart.current
            setDragRange({ start: Math.min(start, current), end: Math.max(start, current) })
          }}
          onPointerUp={(event) => {
            if (dragStart.current === null) {
              return
            }
            const current = timeAt(event.clientX)
            const start = dragStart.current
            dragStart.current = null
            setDragRange(null)
            if (Math.abs(current - start) > (range.to - range.from) * 0.005) {
              onSelectionChange({ start: Math.min(start, current), end: Math.max(start, current) })
            } else {
              // 单击（几乎没拖动）= 清除选区
              onSelectionChange(null)
            }
          }}
          onContextMenu={(event) => {
            event.preventDefault()
            dragStart.current = null
            setDragRange(null)
            onSelectionChange(null)
          }}
        >
          {boundaries.map((at, index) => (
            <span key={`b${index}`} className={styles.boundary} style={{ left: `${pct(at)}%` }} />
          ))}
          {spans.map((span, index) => {
            const outside = preview !== null && (span.endAt < preview.start || span.startAt > preview.end)
            const left = pct(span.startAt)
            const width = Math.max(0.6, pct(span.endAt) - left)
            return (
              <span
                key={`s${index}`}
                className={styles.span}
                data-kind={span.kind}
                data-error={span.error || undefined}
                data-outside={outside || undefined}
                style={{ left: `${left}%`, width: `${width}%`, '--lane': laneOf(span.kind) } as React.CSSProperties}
              />
            )
          })}
          {preview !== null ? (
            ['selection', 'selectionEdges'].map((cls) => (
              <div
                key={cls}
                className={styles[cls as 'selection' | 'selectionEdges']}
                style={{ left: `${pct(preview.start)}%`, width: `${Math.max(0.2, pct(preview.end) - pct(preview.start))}%` }}
              />
            ))
          ) : null}
        </div>
      </div>
    </div>
  )
}
