import { useTranslate } from '../../i18n/index.js'
import clsx from 'clsx'
import { memo, useState } from 'react'
import {
  IconCheckedOutline14,
  IconChevronDownOutline14,
  IconChevronRightOutline14,
  IconWarningOutline16,
} from '../base/icons.js'
import type { ToolStatus } from '../../services/chat/view.js'
import styles from './PiToolCard.module.css'

/** 参数摘要：对象取首个非空字符串字段（多数工具的第一个参数就是命令 / 路径），否则按单行原文 */
const summarizeArgs = (args: string) => {
  const raw = args.trim()
  if (!raw) {
    return ''
  }
  try {
    const parsed: unknown = JSON.parse(raw)
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
      for (const value of Object.values(parsed as Record<string, unknown>)) {
        if (typeof value === 'string' && value.trim()) {
          return value.replace(/\s+/g, ' ')
        }
      }
    }
  } catch {
    // 流式截断或非 JSON 参数：按原文单行显示
  }
  return raw.replace(/\s+/g, ' ')
}

/** 摘录压成一行，供折叠时预览 */
const toLine = (text: string) => text.replace(/\s+/g, ' ').trim()

/**
 * pi-moon 工具卡片：内核工具执行的独立块（区别于 deepseek 专属的 server_tool_use 搜索卡片）。
 * 执行中显示 spinner，完成显示 ✓ / ⚠ 与结果摘录；点击展开参数与摘录全文。
 */
export const PiToolCard = memo(function PiToolCard({
  name,
  args,
  status,
  text,
  interrupted,
}: {
  name: string
  args: string
  status: ToolStatus
  text: string
  interrupted: boolean
}) {
  const t = useTranslate()
  const [open, setOpen] = useState(false)
  const wip = status === 'wip'
  const failed = status === 'failed'
  const summary = summarizeArgs(args)
  const preview = toLine(text)
  const detail = args.trim() !== '' || text.trim() !== ''
  const previewText = wip
    ? preview || t('groupTitleToolRun')
    : preview || (failed ? t(interrupted ? 'piToolStopped' : 'piToolFailed') : '')
  return (
    <div className={clsx(styles.card, failed && styles.failed)}>
      <div
        className={clsx(styles.header, detail && styles.clickable)}
        onClick={detail ? () => setOpen((value) => !value) : undefined}
      >
        <span className={styles.status}>
          {wip ? (
            <span className={styles.spinner} />
          ) : failed ? (
            <IconWarningOutline16 />
          ) : (
            <IconCheckedOutline14 />
          )}
        </span>
        <span className={styles.name}>{name}</span>
        {summary ? (
          <span className={styles.args} title={summary}>
            {summary}
          </span>
        ) : null}
        {detail ? (
          <span className={styles.chevron}>
            {open ? <IconChevronDownOutline14 /> : <IconChevronRightOutline14 />}
          </span>
        ) : null}
      </div>
      {!open && previewText ? <div className={styles.preview}>{previewText}</div> : null}
      {open ? (
        <div className={styles.detail}>
          {summary ? (
            <div className={styles.section}>
              <span className={styles.sectionLabel}>{t('piToolArgs')}</span>
              <pre className={styles.sectionText}>{args}</pre>
            </div>
          ) : null}
          {text.trim() ? (
            <div className={styles.section}>
              <span className={styles.sectionLabel}>{t('piToolResult')}</span>
              <pre className={styles.sectionText}>{text}</pre>
            </div>
          ) : null}
        </div>
      ) : null}
    </div>
  )
})
