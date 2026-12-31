import { create } from 'zustand'

/**
 * 会话页「对话 / 轨迹」标签页状态（阶段 3）。按会话 id 记忆：切走再切回来，
 * 停留在离开时的标签；仅存内存（刷新后回到「对话」，不做持久化）。
 */
export type SessionTab = 'chat' | 'trace'

type SessionViewState = {
  tabs: Record<string, SessionTab>
}

export const useSessionViewState = create<SessionViewState>(() => ({ tabs: {} }))

/** 非组件调用方读某会话的当前标签（默认「对话」） */
export const getSessionTab = (sessionId: string): SessionTab =>
  useSessionViewState.getState().tabs[sessionId] ?? 'chat'

/** 组件订阅某会话的当前标签 */
export const useSessionTab = (sessionId: string): SessionTab =>
  useSessionViewState((state) => state.tabs[sessionId] ?? 'chat')

/** 切换某会话的标签（SessionTabs 调用） */
export const setSessionTab = (sessionId: string, tab: SessionTab): void => {
  useSessionViewState.setState((state) => ({ tabs: { ...state.tabs, [sessionId]: tab } }))
}
