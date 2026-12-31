import { useState } from 'react'
import { Menu, type MenuOption } from '../base/Menu.js'
import {
  IconChevronRightOutline14,
  IconEditOutline16,
  IconNewChatOutline20,
  IconPaperclipOutline16,
  IconPlusOutline16,
  IconThinkOutline16,
} from '../base/icons.js'
import { IconButton } from '../base/IconButton.js'
import { openModelPicker } from './ModelPicker.js'
import { newChat } from '../../services/chat/store.js'
import { ensureSkills, loadSkills, useServerStore } from '../../services/server.js'
import { useTranslate } from '../../i18n/index.js'
import styles from './PlusMenu.module.css'

type Panel = 'root' | 'skills'

/**
 * composer 左下角的「+」菜单（阶段 2）：取代回形针按钮。四项 —— 上传文件
 * （现有 hidden file input 经回调打开）/ 插入技能（二级列表 = GET /api/skills，
 * 选中后在草稿开头插入 `/skill:<name> `，内核 expand_skill_input 只认前缀）/
 * 选择模型（打开阶段 1 的模型位）/ 新会话。菜单向上展开，不遮挡发送键。
 */
export const PlusMenu = ({
  sessionId,
  disabled,
  onPickFiles,
  onInsertSkill,
}: {
  sessionId: string | null
  /** 导入历史等场景整体禁用（回形针时代的语义） */
  disabled?: boolean
  /** 打开文件选择器（hidden input 由 ChatInput 持有并共享） */
  onPickFiles: () => void
  /** 把 /skill:<name> 插到草稿开头并聚焦 textarea（实现留在 ChatInput） */
  onInsertSkill: (name: string) => void
}) => {
  const t = useTranslate()
  const [panel, setPanel] = useState<Panel>('root')
  const skills = useServerStore((state) => state.skills)
  const status = useServerStore((state) => state.status)

  // 每次打开都回根面板，并按需拉技能清单（已就绪不重复拉；关菜单无需处理 ——
  // 面板状态在下次打开时重置）。
  const openRoot = (toggle: () => void) => {
    setPanel('root')
    ensureSkills()
    toggle()
  }

  const noSkills = status === 'ready' && skills.length === 0

  const options: MenuOption[] =
    panel === 'root'
      ? [
          {
            key: 'upload',
            label: t('uploadFile'),
            icon: <IconPaperclipOutline16 />,
            onSelect: onPickFiles,
          },
          {
            key: 'skills',
            label: t('plusInsertSkill'),
            icon: <IconEditOutline16 />,
            disabled: noSkills,
            title: noSkills ? t('plusNoSkills') : undefined,
            keepOpen: true,
            onSelect: () => {
              // 上次拉取失败（如服务端刚重启）时再进二级面板前重试一次。
              if (status === 'error') {
                ensureSkills()
              }
              setPanel('skills')
            },
          },
          {
            key: 'model',
            label: t('plusPickModel'),
            icon: <IconThinkOutline16 />,
            onSelect: () => openModelPicker(sessionId),
          },
          {
            key: 'newChat',
            label: t('plusNewChat'),
            icon: (
              <span className={styles.iconFit}>
                <IconNewChatOutline20 />
              </span>
            ),
            onSelect: () => newChat(),
          },
        ]
      : [
          {
            key: 'back',
            label: t('plusMenu'),
            icon: (
              <span className={styles.backIcon}>
                <IconChevronRightOutline14 />
              </span>
            ),
            keepOpen: true,
            onSelect: () => setPanel('root'),
          },
          ...skills.map(
            (skill): MenuOption => ({
              key: `skill:${skill.name}`,
              label: skill.name,
              icon: <IconEditOutline16 />,
              title: skill.description === '' ? undefined : skill.description,
              onSelect: () => onInsertSkill(skill.name),
            })
          ),
          // 清单为空：提示行（打开根面板时已 ensureSkills，正常不会走到）。
          ...(status === 'ready' && skills.length === 0
            ? [
                {
                  key: 'noSkills',
                  label: t('plusNoSkills'),
                  icon: null,
                  disabled: true,
                  onSelect: () => {},
                },
              ]
            : []),
          // 拉取失败：提示行点击重试。
          ...(status === 'error'
            ? [
                {
                  key: 'skillsError',
                  label: t('plusSkillsLoadFailed'),
                  icon: null,
                  keepOpen: true,
                  onSelect: () => {
                    void loadSkills().catch(() => {})
                  },
                },
              ]
            : []),
        ]

  return (
    <Menu options={options} side="top" maxHeight={320}>
      {({ open, toggle }) => (
        <IconButton
          size="m"
          tone="primary"
          icon={<IconPlusOutline16 />}
          tooltip={t('plusMenu')}
          disabled={disabled}
          aria-haspopup="menu"
          aria-expanded={open}
          onClick={() => openRoot(toggle)}
        />
      )}
    </Menu>
  )
}
