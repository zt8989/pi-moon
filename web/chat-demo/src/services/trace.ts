import { create } from 'zustand'
import { API_ORIGIN, request } from './api/client.js'

/**
 * pi-moon：轨迹接口（阶段 3「对话 / 轨迹」标签页）。
 * 服务端 GET /api/sessions/{id}/trace?detail=200 下发按发生顺序排列的节点；
 * GET …/trace/node/{nid} 下发单节点全文（detail 不截断）。
 * detail 默认截 200 字（has_more 标记），展开时按需拉全文。
 */

/** 节点状态：pending 未闭合（无耗时），ok / error / aborted 已闭合 */
export type TraceNodeStatus = 'pending' | 'ok' | 'error' | 'aborted'

/** 单条轨迹记录；kind 是内核的 canonical 名（turn.start 等），kind_name 是粗分类 */
export type TraceNode = {
  id: string
  parent_id: string | null
  kind: string
  kind_name: string
  status: TraceNodeStatus
  label: string
  detail?: string
  has_more?: boolean
  meta: Record<string, string>
  created_at: number
  ended_at: number | null
  duration_ms: number | null
  has_message: boolean
  message_head?: string
}

export type TraceStats = {
  turns: number
  steps: number
  tool_calls: number
  errors: number
  duration_ms: number
}

export type TraceTree = {
  session_id: string
  tip_id: string | null
  next_seq: number
  stats: TraceStats
  /** 按发生顺序（= created_at 顺序）排列 */
  nodes: TraceNode[]
}

type TraceEntry = {
  tree?: TraceTree
  status: 'idle' | 'loading' | 'ready' | 'error'
}

type TraceState = {
  bySession: Record<string, TraceEntry>
}

export const useTraceStore = create<TraceState>(() => ({ bySession: {} }))

const { getState, setState } = useTraceStore

const setEntry = (sessionId: string, entry: TraceEntry) => {
  setState((state) => ({ bySession: { ...state.bySession, [sessionId]: entry } }))
}

/** 服务端 web_trace_node_json / web_trace_json 下发的节点解析；坏条目跳过 */
const toNode = (value: unknown): TraceNode | null => {
  if (typeof value !== 'object' || value === null) {
    return null
  }
  const record = value as Record<string, unknown>
  if (typeof record.id !== 'string' || typeof record.kind !== 'string') {
    return null
  }
  const meta: Record<string, string> = {}
  if (typeof record.meta === 'object' && record.meta !== null) {
    for (const [key, val] of Object.entries(record.meta as Record<string, unknown>)) {
      if (typeof val === 'string') {
        meta[key] = val
      }
    }
  }
  return {
    id: record.id,
    parent_id: typeof record.parent_id === 'string' ? record.parent_id : null,
    kind: record.kind,
    kind_name: typeof record.kind_name === 'string' ? record.kind_name : '',
    status:
      record.status === 'pending' || record.status === 'ok' || record.status === 'aborted'
        ? record.status
        : 'error',
    label: typeof record.label === 'string' ? record.label : '',
    ...(typeof record.detail === 'string' ? { detail: record.detail } : {}),
    ...(record.has_more === true ? { has_more: true } : {}),
    meta,
    created_at: typeof record.created_at === 'number' ? record.created_at : 0,
    ended_at: typeof record.ended_at === 'number' ? record.ended_at : null,
    duration_ms: typeof record.duration_ms === 'number' ? record.duration_ms : null,
    has_message: record.has_message === true,
    ...(typeof record.message_head === 'string' && record.message_head !== ''
      ? { message_head: record.message_head }
      : {}),
  }
}

const toTree = (value: unknown): TraceTree | null => {
  if (typeof value !== 'object' || value === null) {
    return null
  }
  const record = value as Record<string, unknown>
  if (typeof record.session_id !== 'string' || !Array.isArray(record.nodes)) {
    return null
  }
  const statsRecord = (typeof record.stats === 'object' && record.stats !== null
    ? record.stats
    : {}) as Record<string, unknown>
  const nodes = record.nodes.map(toNode).filter((node): node is TraceNode => node !== null)
  return {
    session_id: record.session_id,
    tip_id: typeof record.tip_id === 'string' ? record.tip_id : null,
    next_seq: typeof record.next_seq === 'number' ? record.next_seq : 0,
    stats: {
      turns: typeof statsRecord.turns === 'number' ? statsRecord.turns : 0,
      steps: typeof statsRecord.steps === 'number' ? statsRecord.steps : 0,
      tool_calls: typeof statsRecord.tool_calls === 'number' ? statsRecord.tool_calls : 0,
      errors: typeof statsRecord.errors === 'number' ? statsRecord.errors : 0,
      duration_ms: typeof statsRecord.duration_ms === 'number' ? statsRecord.duration_ms : 0,
    },
    nodes,
  }
}

/** 同一会话的并发拉取合并成一个请求（1s 轮询 + 回合收尾可能同时触发） */
const inflight = new Map<string, Promise<void>>()

/**
 * 拉取并缓存轨迹。已有数据时静默刷新（失败保留旧数据），
 * 没有数据时置 loading / error（供空态与失败重试区分）。
 */
export const refreshTrace = async (sessionId: string, signal?: AbortSignal): Promise<void> => {
  const pending = inflight.get(sessionId)
  if (pending) {
    return pending
  }
  const task = (async () => {
    const known = getState().bySession[sessionId]
    if (known === undefined) {
      setEntry(sessionId, { status: 'loading' })
    }
    try {
      const response = await request(
        `${API_ORIGIN}/api/sessions/${encodeURIComponent(sessionId)}/trace`,
        { signal }
      )
      const tree = toTree(await response.json())
      if (!tree) {
        throw new Error('invalid trace response')
      }
      setEntry(sessionId, { tree, status: 'ready' })
    } catch (error) {
      if (signal?.aborted) {
        return
      }
      if (known === undefined) {
        setEntry(sessionId, { status: 'error' })
      }
      throw error
    } finally {
      inflight.delete(sessionId)
    }
  })()
  inflight.set(sessionId, task)
  return task
}

/** 单节点全文（detail 不截断）；失败抛错，调用方把行保持截断态 */
export const fetchTraceNodeDetail = async (
  sessionId: string,
  nodeId: string,
  signal?: AbortSignal
): Promise<string> => {
  const response = await request(
    `${API_ORIGIN}/api/sessions/${encodeURIComponent(sessionId)}/trace/node/${encodeURIComponent(nodeId)}`,
    { signal }
  )
  const body: unknown = await response.json()
  if (typeof body !== 'object' || body === null) {
    throw new Error('invalid trace node response')
  }
  const detail = (body as Record<string, unknown>).detail
  if (typeof detail !== 'string') {
    throw new Error('invalid trace node response')
  }
  return detail
}
