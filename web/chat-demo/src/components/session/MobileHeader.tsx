import { IconMenuOutline20, IconNewChatOutline20 } from '../base/icons.js'
import { useTranslate } from '../../i18n/index.js'
import { newChat } from '../../services/chat/store.js'
import { IconButton } from '../base/IconButton.js'
import { openMobileSider } from '../sider/mobileSiderState.js'
import { SessionTabs } from './SessionTabs.js'
import styles from './MobileHeader.module.css'

/**
 * 移动端顶栏：左侧菜单打开侧边栏；会话页再显示标题与开启新对话。
 * 会话页（sessionId 有值）在顶栏下方渲染「对话 / 轨迹」分段控件。
 */
export const MobileHeader = ({ title, sessionId }: { title?: string; sessionId?: string }) => {
  const t = useTranslate()
  return (
    <div className={styles.header}>
      <div className={styles.row}>
        <IconButton
          size="xl"
          tone="primary"
          icon={<IconMenuOutline20 />}
          aria-label={t('expandSiderbarButton')}
          onClick={openMobileSider}
        />
        {title === undefined ? null : (
          <>
            <div className={styles.title}>{title}</div>
            <IconButton
              size="xl"
              tone="primary"
              icon={<IconNewChatOutline20 />}
              aria-label={t('newChat')}
              onClick={newChat}
            />
          </>
        )}
      </div>
      {sessionId !== undefined ? <SessionTabs sessionId={sessionId} variant="segmented" /> : null}
    </div>
  )
}
