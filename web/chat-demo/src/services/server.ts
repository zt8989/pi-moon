import { create } from 'zustand'
import { API_ORIGIN, request } from './api/client.js'

/**
 * pi-moon：GET /api/skills 的技能条目（服务端 web_skills_json 下发，阶段 2）。
 * description 供菜单行的悬停提示；disable_model_invocation 仅透传
 * （「插入技能」走 /skill:<name> 显式展开，不受该开关影响）。
 */
export type SkillInfo = {
  name: string
  description: string
  disable_model_invocation: boolean
}

type ServerState = {
  /** 启动时装载的技能清单；打开「+」菜单时经 ensureSkills 按需拉取 */
  skills: SkillInfo[]
  status: 'idle' | 'loading' | 'ready' | 'error'
}

export const useServerStore = create<ServerState>(() => ({
  skills: [],
  status: 'idle',
}))

const { getState } = useServerStore

/** 解析 GET /api/skills 响应体；坏条目跳过（name 缺失 / 非对象） */
const toSkillInfo = (value: unknown): SkillInfo | null => {
  if (typeof value !== 'object' || value === null) {
    return null
  }
  const record = value as Record<string, unknown>
  if (typeof record.name !== 'string' || record.name === '') {
    return null
  }
  return {
    name: record.name,
    description: typeof record.description === 'string' ? record.description : '',
    disable_model_invocation: record.disable_model_invocation === true,
  }
}

/** 拉取技能清单（GET /api/skills）；失败置 error，由调用方决定何时重试 */
export const loadSkills = async (signal?: AbortSignal): Promise<void> => {
  useServerStore.setState({ status: 'loading' })
  try {
    const response = await request(`${API_ORIGIN}/api/skills`, {
      method: 'GET',
      headers: { 'Content-Type': 'application/json' },
      signal,
    })
    const body: unknown = await response.json()
    if (!Array.isArray(body)) {
      throw new Error('invalid /api/skills response')
    }
    const skills = body
      .map(toSkillInfo)
      .filter((skill): skill is SkillInfo => skill !== null)
    useServerStore.setState({ skills, status: 'ready' })
  } catch (error) {
    useServerStore.setState({ status: 'error' })
    throw error
  }
}

/** 打开「+」菜单时按需拉取；已就绪不重复拉，失败后下次打开重试 */
export const ensureSkills = (): void => {
  const { status } = getState()
  if (status === 'idle' || status === 'error') {
    void loadSkills().catch(() => {})
  }
}
