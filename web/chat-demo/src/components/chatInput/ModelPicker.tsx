import { create } from 'zustand'
import clsx from 'clsx'
import { useEffect, useLayoutEffect, useState } from 'react'
import { createPortal } from 'react-dom'
import {
  useAnchoredPosition,
  useDismiss,
} from '../base/anchored.js'
import {
  IconCheckOutline16,
  IconChevronDownOutline14,
  IconChevronRightOutline14,
  IconThinkOutline14,
} from '../base/icons.js'
import { setSessionModel, useChatStore } from '../../services/chat/store.js'
import {
  setPendingSelection,
  useModelsStore,
  usePendingSelection,
  useServerDefault,
  type ChatModelInfo,
} from '../../services/models.js'
import { useTranslate, type TranslationKey } from '../../i18n/index.js'
import chatInputStyles from './ChatInput.module.css'
import styles from './ModelPicker.module.css'

/** 思考档位 → i18n 键；全集之外的档位（未来服务端扩展）原样展示 */
const levelKey = (level: string): TranslationKey | null => {
  switch (level) {
    case 'off':
      return 'levelOff'
    case 'minimal':
      return 'levelMinimal'
    case 'low':
      return 'levelLow'
    case 'medium':
      return 'levelMedium'
    case 'high':
      return 'levelHigh'
    case 'xhigh':
      return 'levelXhigh'
    case 'max':
      return 'levelMax'
    default:
      return null
  }
}

/**
 * 阶段 2 的「+」菜单经此打开模型位：记录目标会话与自增令牌，
 * 对应会话的 ModelPicker 订阅到令牌变化时展开自己的菜单。
 */
const useModelPickerRequest = create<{ sessionId: string | null; token: number }>(() => ({
  sessionId: null,
  token: 0,
}))

export const openModelPicker = (sessionId: string | null) => {
  useModelPickerRequest.setState((state) => ({ sessionId, token: state.token + 1 }))
}

type Panel = 'model' | 'levels'

/**
 * composer 的模型位（issue #51）：胶囊显示「模型显示名 · 思考档位」，未选显示
 * 「默认模型」。两级菜单：模型（「默认（服务端）」+ 按 provider 分组）→ 思考档位
 * （所选模型公布的 thinking_levels，≤1 档时跳过）。选择写进会话（sessionId=null
 * 时先写待定选择，首条消息落到新会话），下一轮发送随请求头生效。
 */
export const ModelPicker = ({ sessionId }: { sessionId: string | null }) => {
  const t = useTranslate()
  const [open, setOpen] = useState(false)
  const [panel, setPanel] = useState<Panel>('model')
  const [levelTarget, setLevelTarget] = useState<ChatModelInfo | null>(null)

  const models = useModelsStore((state) => state.models)
  const session = useChatStore((state) =>
    sessionId !== null && Object.hasOwn(state.sessionCache, sessionId)
      ? state.sessionCache[sessionId]
      : undefined
  )
  const pending = usePendingSelection((state) => state.selection)
  const serverDefault = useServerDefault(sessionId)

  const selectedModel = sessionId === null ? (pending?.model ?? null) : (session?.model ?? null)
  const selectedProvider =
    sessionId === null ? (pending?.provider ?? null) : (session?.provider ?? null)
  const selectedLevel =
    sessionId === null ? pending?.thinkingLevel : session?.thinkingLevel

  const close = () => {
    setOpen(false)
    setPanel('model')
    setLevelTarget(null)
  }

  useEffect(
    () =>
      useModelPickerRequest.subscribe((state) => {
        if (state.token > 0 && state.sessionId === sessionId) {
          setPanel('model')
          setLevelTarget(null)
          setOpen(true)
        }
      }),
    [sessionId]
  )

  // 宽度不足时只留模型图标：胶囊允许被 flex 压缩，scrollWidth 超出即藏文字。
  const label =
    selectedModel !== null
      ? selectedLevel !== undefined
        ? `${displayName(selectedModel, selectedProvider, models)} · ${selectedLevel}`
        : displayName(selectedModel, selectedProvider, models)
      : t('modelDefault')

  const { anchorRef, floatingRef, position } = useAnchoredPosition<HTMLButtonElement, HTMLDivElement>(
    open,
    // composer 在视口下部：菜单优先向上展开，右侧对齐触发器。
    {
      side: 'top',
      align: 'end',
      maxHeight: 320,
      minSpace: 160,
      measureKey: `${panel}:${levelTarget?.id ?? ''}`,
    }
  )
  useDismiss(open, [anchorRef, floatingRef], close, { captureEscape: true })

  // 宽度不足时只留图标：加入 ChatInput 的容器级折叠（collapsedToggles）。
  // 判定基准恒为「全部标签展开」的容器自然宽度（先移除折叠类再测溢出），
  // 不随折叠状态自身变化 → 无反馈环抖动；胶囊 flex-shrink:0，溢出能被容器看见。
  // 自己也观察容器与胶囊：模型名 / 档位文案变化或 ChatInput 重渲染重置容器类后，
  // 同口径重测（两处决策函数相同，结果一致，不互相打架）。
  useLayoutEffect(() => {
    const pill = anchorRef.current
    const container = pill?.parentElement
    if (
      !pill ||
      !container ||
      !container.classList.contains(chatInputStyles.toggles)
    ) {
      return
    }
    const update = () => {
      container.classList.remove(chatInputStyles.collapsedToggles)
      container.classList.toggle(
        chatInputStyles.collapsedToggles,
        container.scrollWidth > container.clientWidth
      )
    }
    update()
    const observer = new ResizeObserver(update)
    observer.observe(container)
    observer.observe(pill)
    return () => observer.disconnect()
  })

  const update = (selection: {
    model?: string | null
    provider?: string | null
    thinkingLevel?: string
  }) => {
    if (sessionId === null) {
      const current = usePendingSelection.getState().selection ?? { model: null, provider: null }
      setPendingSelection({ ...current, ...selection })
    } else {
      setSessionModel(sessionId, selection)
    }
  }

  const pickModel = (model: ChatModelInfo) => {
    const levels = model.thinking_levels
    const keep =
      selectedLevel !== undefined && levels.includes(selectedLevel) ? selectedLevel : undefined
    if (selectedModel !== model.id || selectedProvider !== model.owned_by) {
      update({ model: model.id, provider: model.owned_by, thinkingLevel: keep })
    } else if (keep !== selectedLevel) {
      update({ thinkingLevel: keep })
    }
    if (levels.length > 1) {
      setLevelTarget(model)
      setPanel('levels')
    } else {
      close()
    }
  }

  const pickDefault = () => {
    update({ model: null, provider: null, thinkingLevel: undefined })
    close()
  }

  const pickLevel = (level: string) => {
    update({ thinkingLevel: level })
    close()
  }

  // 按 owned_by 分组，保持 /models 的清单顺序。
  const groups = new Map<string, ChatModelInfo[]>()
  for (const model of models) {
    const bucket = groups.get(model.owned_by)
    if (bucket) {
      bucket.push(model)
    } else {
      groups.set(model.owned_by, [model])
    }
  }

  return (
    <>
      <button
        ref={anchorRef}
        type="button"
        className={styles.pill}
        aria-label={t('modelPicker')}
        aria-haspopup="menu"
        aria-expanded={open}
        onClick={() => (open ? close() : setOpen(true))}
      >
        <span className={styles.icon}>
          <IconThinkOutline14 />
        </span>
        <span className={clsx(chatInputStyles.toggleLabel, styles.label)}>{label}</span>
        <span className={styles.arrow}>
          <IconChevronDownOutline14 />
        </span>
      </button>
      {open ? (
        createPortal(
          <div
            ref={floatingRef}
            className={styles.menu}
            style={position ?? undefined}
            role="menu"
            aria-label={t('modelPicker')}
          >
            {panel === 'model' ? (
              <>
                <div
                  role="menuitemradio"
                  aria-checked={selectedModel === null}
                  className={styles.option}
                  onClick={pickDefault}
                >
                  <span className={styles.optionText}>
                    {t('modelMenuDefault')}
                    {serverDefault.model ? (
                      <span className={styles.optionSub}>
                        {' '}
                        {displayName(serverDefault.model, null, models)}
                      </span>
                    ) : null}
                  </span>
                  {selectedModel === null ? <IconCheckOutline16 /> : null}
                </div>
                {models.length === 0 ? (
                  <div className={clsx(styles.option, styles.empty)}>{t('modelPickerEmpty')}</div>
                ) : (
                  [...groups.entries()].map(([provider, groupModels]) => (
                    <div key={provider} role="group" aria-label={provider}>
                      {provider ? <div className={styles.group}>{provider}</div> : null}
                      {groupModels.map((model) => (
                        <div
                          key={`${provider}:${model.id}`}
                          role="menuitemradio"
                          aria-checked={selectedModel === model.id}
                          className={styles.option}
                          title={model.id}
                          onClick={() => pickModel(model)}
                        >
                          <span className={styles.optionText}>{model.display_name}</span>
                          {selectedModel === model.id ? <IconCheckOutline16 /> : null}
                        </div>
                      ))}
                    </div>
                  ))
                )}
              </>
            ) : levelTarget ? (
              <>
                <button type="button" className={styles.back} onClick={() => setPanel('model')}>
                  <span className={styles.backIcon}>
                    <IconChevronRightOutline14 />
                  </span>
                  <span className={styles.optionText}>
                    {displayName(levelTarget.id, levelTarget.owned_by, models)}
                  </span>
                </button>
                <div className={styles.group}>{t('thinkingLevel')}</div>
                {levelTarget.thinking_levels.map((level) => {
                  const key = levelKey(level)
                  return (
                    <div
                      key={level}
                      role="menuitemradio"
                      aria-checked={selectedLevel === level}
                      className={styles.option}
                      onClick={() => pickLevel(level)}
                    >
                      <span className={styles.optionText}>{key ? t(key) : level}</span>
                      {selectedLevel === level ? <IconCheckOutline16 /> : null}
                    </div>
                  )
                })}
              </>
            ) : null}
          </div>,
          document.body
        )
      ) : null}
    </>
  )
}

/** 模型显示名：按 provider 精确匹配清单条目；清单里没有（如服务端默认不在清单）时原样展示 id */
const displayName = (
  modelId: string,
  provider: string | null,
  models: ChatModelInfo[]
): string => {
  const found = models.find(
    (model) => model.id === modelId && (provider === null || model.owned_by === provider)
  )
  return found?.display_name ?? modelId
}
