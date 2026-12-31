import { useEffect } from 'react'
import { create } from 'zustand'
import { API_ORIGIN, request } from './api/client.js'

/**
 * pi-moon：GET /models 的清单模型（服务端 bridge_models 下发，issue #51）。
 * thinkingLevels 是服务端按模型能力推导的思考档位（reasoning=false 为空数组）。
 */
export type ChatModelInfo = {
  id: string
  display_name: string
  owned_by: string
  reasoning: boolean
  thinking_levels: string[]
}

/** 单个页面会话的服务端默认（该会话绑定内核会话的当前模型 / 档位） */
export type ServerDefault = { model: string; thinking: string }

type ModelsState = {
  /** 全量清单（与 provider 无关的扁平列表，页面按 owned_by 分组展示） */
  models: ChatModelInfo[]
  /** 未绑定会话（新对话）时的服务端默认 */
  defaultModel: string
  defaultThinking: string
  /** 清单加载状态；loadModels 只在启动时调一次，失败不再自动重试 */
  status: 'idle' | 'loading' | 'ready' | 'error'
  /** 各页面会话的服务端默认（切会话时经 refreshServerDefault 复取 /models） */
  bySession: Record<string, ServerDefault>
}

export const useModelsStore = create<ModelsState>(() => ({
  models: [],
  defaultModel: '',
  defaultThinking: 'off',
  status: 'idle',
  bySession: {},
}))

const { getState: get, setState: set } = useModelsStore

/** 新对话（sessionId=null）的服务端默认在 bySession 里的键 */
const NEW_SESSION_KEY = '(new)'

/** 解析 GET /models 响应体；字段缺失按旧版服务端兼容（reasoning=true / 空档位表） */
const toModelInfo = (value: unknown): ChatModelInfo | null => {
  if (typeof value !== 'object' || value === null) {
    return null
  }
  const record = value as Record<string, unknown>
  if (typeof record.id !== 'string' || record.id === '') {
    return null
  }
  return {
    id: record.id,
    display_name: typeof record.display_name === 'string' ? record.display_name : record.id,
    owned_by: typeof record.owned_by === 'string' ? record.owned_by : '',
    reasoning: record.reasoning !== false,
    thinking_levels: Array.isArray(record.thinking_levels)
      ? record.thinking_levels.filter((level): level is string => typeof level === 'string')
      : [],
  }
}

/**
 * 拉取模型清单（GET /models）。sessionId 缺省时无会话头，更新全局清单与默认；
 * 带 sessionId 时只把响应里的 default/default_thinking 记为该会话的服务端默认
 * （清单与全局默认不覆盖）。
 */
export const loadModels = async (sessionId?: string, signal?: AbortSignal): Promise<void> => {
  const response = await request(`${API_ORIGIN}/models`, {
    method: 'GET',
    headers: {
      'Content-Type': 'application/json',
      ...(sessionId !== undefined ? { 'x-pi-moon-session': sessionId } : {}),
    },
    signal,
  })
  const body: unknown = await response.json()
  if (typeof body !== 'object' || body === null) {
    throw new Error('invalid /models response')
  }
  const record = body as Record<string, unknown>
  const models = Array.isArray(record.data)
    ? record.data.map(toModelInfo).filter((model): model is ChatModelInfo => model !== null)
    : []
  const defaultModel = typeof record.default === 'string' ? record.default : ''
  const defaultThinking =
    typeof record.default_thinking === 'string' ? record.default_thinking : 'off'
  set((state) =>
    sessionId === undefined
      ? { models, defaultModel, defaultThinking, status: 'ready' as const }
      : {
          bySession: {
            ...state.bySession,
            [sessionId]: { model: defaultModel, thinking: defaultThinking },
          },
        }
  )
}

/** 清单加载入口：App 启动时调用一次（无会话头，拿全局默认） */
export const initModels = (): void => {
  if (get().status !== 'idle') {
    return
  }
  set({ status: 'loading' })
  void loadModels().catch(() => {
    set({ status: 'error' })
  })
}

/**
 * 切会话时复取该会话的服务端默认（useServerDefault，规划 §2.3）。
 * 结果记入 bySession；失败静默（展示回退到全局默认）。已缓存的会话不重复拉。
 */
export const refreshServerDefault = (sessionId: string | null): void => {
  if (sessionId === null) {
    // 新对话的服务端默认 = 启动时的全局默认；清单还没拉过就顺手拉一次。
    if (get().status === 'idle' || get().status === 'error') {
      initModels()
    }
    return
  }
  if (get().bySession[sessionId] !== undefined) {
    return
  }
  void loadModels(sessionId).catch(() => {})
}

/**
 * 某个页面会话的服务端默认（hook）：按需复取 /models，未取到前回退全局默认。
 * 供 ModelPicker 标注「默认」一档当前指向的模型。
 */
export const useServerDefault = (sessionId: string | null): ServerDefault => {
  const defaultModel = useModelsStore((state) => state.defaultModel)
  const defaultThinking = useModelsStore((state) => state.defaultThinking)
  const key = sessionId === null ? NEW_SESSION_KEY : sessionId
  const cached = useModelsStore((state) => state.bySession[key])
  useEffect(() => {
    refreshServerDefault(sessionId)
  }, [sessionId])
  return cached ?? { model: defaultModel, thinking: defaultThinking }
}

/**
 * 新对话（sessionId=null）下、尚未落到会话上的模型选择：欢迎页先写这里，
 * 首条消息建会话时由 sendMessage 应用并清空。
 */
export type PendingSelection = {
  model: string | null
  provider: string | null
  thinkingLevel?: string
}

type PendingState = { selection: PendingSelection | null }

export const usePendingSelection = create<PendingState>(() => ({ selection: null }))

export const setPendingSelection = (selection: PendingSelection | null) => {
  usePendingSelection.setState({ selection })
}

export const takePendingSelection = (): PendingSelection | null => {
  const { selection } = usePendingSelection.getState()
  if (selection) {
    usePendingSelection.setState({ selection: null })
  }
  return selection
}
