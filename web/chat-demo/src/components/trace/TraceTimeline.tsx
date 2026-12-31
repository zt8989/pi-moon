import { useMemo } from 'react'
import { useTranslate } from '../../i18n/index.js'
import type { TraceNode } from '../../services/trace.js'
import styles from './TraceView.module.css'

/**
 * Overview 时间轴（3b）：每轮一行 CSS 条形，按 created_at 归一化到本会话
 * 首尾时间。助手条简化为单条 + 刻度（每个 llm.result 的 created_at = 解码
 * 起点刻度）；pending 只画开始刻度，不虚构耗时。
 */
type TurnSpan = {
  label: string
  pending: boolean
  startAt: number
  endAt: number
  ticks: number[]
}

const buildSpans = (nodes: TraceNode[]): TurnSpan[] => {
  const spans: TurnSpan[] = []
  let open: TurnSpan | null = null
  for (const node of nodes) {
    if (node.kind === 'turn.start') {
      open = { label: node.label, pending: true, startAt: node.created_at, endAt: node.created_at, ticks: [] }
      spans.push(open)
    } else if (open !== null) {
      if (node.kind === 'llm.result') {
        open.ticks.push(node.created_at)
      } else if (node.kind === 'turn.end') {
        open.pending = false
        open.endAt = node.ended_at ?? node.created_at
        open = null
      }
    }
  }
  return spans
}

export const TraceTimeline = ({ nodes }: { nodes: TraceNode[] }) => {
  const t = useTranslate()
  const spans = useMemo(() => buildSpans(nodes), [nodes])
  const range = useMemo(() => {
    let from = Number.POSITIVE_INFINITY
    let to = Number.NEGATIVE_INFINITY
    for (const node of nodes) {
      from = Math.min(from, node.created_at)
      to = Math.max(to, node.ended_at ?? node.created_at)
    }
    // 全 pending（刚发第一条消息）时区间为 0：抬一个最小刻度避免除零。
    if (!Number.isFinite(from) || to <= from) {
      return { from, to: from + 1 }
    }
    return { from, to }
  }, [nodes])

  if (spans.length === 0) {
    return null
  }
  const pct = (timestamp: number) => {
    const ratio = (timestamp - range.from) / (range.to - range.from)
    return Math.min(100, Math.max(0, ratio * 100))
  }

  return (
    <div className={styles.timeline} role="img" aria-label={t('traceTimeline')}>
      {spans.map((span, index) => {
        const left = pct(span.startAt)
        return (
          <div className={styles.timelineRow} key={index}>
            <span className={styles.timelineLabel} title={span.label}>
              {span.label}
            </span>
            <div className={styles.track}>
              {span.pending ? (
                <span
                  className={styles.tick}
                  style={{ left: `${left}%` }}
                  title={span.label}
                />
              ) : (
                <>
                  <span
                    className={styles.bar}
                    style={{ left: `${left}%`, width: `${Math.max(0.5, pct(span.endAt) - left)}%` }}
                    title={span.label}
                  />
                  {span.ticks.map((timestamp, tickIndex) => (
                    <span key={tickIndex} className={styles.tick} style={{ left: `${pct(timestamp)}%` }} />
                  ))}
                </>
              )}
            </div>
          </div>
        )
      })}
    </div>
  )
}
