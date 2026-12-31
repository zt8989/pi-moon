import clsx from 'clsx'
import { useIsMobile } from '../../app/viewport.js'
import { useTranslate } from '../../i18n/index.js'
import type { Session } from '../../services/chat/types.js'
import { ChatInput } from '../chatInput/ChatInput.js'
import { MessageList } from '../messages/MessageList.js'
import { TraceView } from '../trace/TraceView.js'
import { MobileHeader } from './MobileHeader.js'
import { SessionTabs } from './SessionTabs.js'
import { useSessionTab } from './sessionViewState.js'
import styles from './SessionView.module.css'

/**
 * 会话页：标题栏（含「对话 / 轨迹」标签行，移动端为顶栏 + 分段控件）+
 * 消息列表或轨迹视图 + 输入框吸底。composer 在两种标签下共用同一个实例
 *（不随切换重挂），草稿不会丢。
 */
export const SessionView = ({
  session,
  streaming,
  siderCollapsed,
}: {
  session: Session
  streaming: boolean
  siderCollapsed: boolean
}) => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const tab = useSessionTab(session.id)
  const title = session.title || t('untitledChat')
  return (
    <div className={styles.view}>
      {isMobile ? (
        <MobileHeader title={title} sessionId={session.id} />
      ) : (
        <div className={styles.header}>
          <div className={clsx(styles.title, siderCollapsed && styles.withCollapsedSider)}>
            {title}
          </div>
          <SessionTabs sessionId={session.id} variant="tabs" />
        </div>
      )}
      {tab === 'trace' ? (
        <TraceView key={session.id} sessionId={session.id} streaming={streaming} />
      ) : (
        <MessageList session={session} streaming={streaming} />
      )}
      <div className={styles.inputContainer}>
        <ChatInput sessionId={session.id} />
        <div className={styles.caveat}>{t('contentCaveat')}</div>
      </div>
    </div>
  )
}
