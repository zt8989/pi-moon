import clsx from 'clsx'
import { useTranslate } from '../../i18n/index.js'
import { setSessionTab, useSessionTab, type SessionTab } from './sessionViewState.js'
import styles from './SessionTabs.module.css'

/**
 * 「对话 / 轨迹」标签行（阶段 3）。桌面在会话标题右侧是 tab；移动端在顶栏
 * 下方是分段控件。同一套组件，role=tablist，选择按会话记忆（sessionViewState）。
 */
const TABS: { key: SessionTab; labelKey: 'tabChat' | 'tabTrace' }[] = [
  { key: 'chat', labelKey: 'tabChat' },
  { key: 'trace', labelKey: 'tabTrace' },
]

export const SessionTabs = ({
  sessionId,
  variant,
}: {
  sessionId: string
  variant: 'tabs' | 'segmented'
}) => {
  const t = useTranslate()
  const tab = useSessionTab(sessionId)
  const segmented = variant === 'segmented'
  return (
    <div
      className={segmented ? styles.segmentRow : styles.tabRow}
      role="tablist"
      aria-label={t('traceTabs')}
    >
      {TABS.map(({ key, labelKey }) => {
        const selected = tab === key
        return (
          <button
            key={key}
            type="button"
            role="tab"
            aria-selected={selected}
            className={clsx(
              segmented ? styles.segment : styles.tab,
              selected && (segmented ? styles.segmentActive : styles.tabActive)
            )}
            onClick={() => {
              if (!selected) {
                setSessionTab(sessionId, key)
              }
            }}
          >
            {t(labelKey)}
          </button>
        )
      })}
    </div>
  )
}
