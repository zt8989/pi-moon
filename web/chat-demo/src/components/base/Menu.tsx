import clsx from 'clsx'
import { useState, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { useAnchoredPosition, useDismiss, type Side } from './anchored.js'
import styles from './Menu.module.css'

export type MenuOption = {
  key: string
  label: string
  icon: ReactNode
  danger?: boolean
  /** 禁用项置灰不可点（如技能清单为空时的「插入技能」）；提示走 title */
  disabled?: boolean
  /** true = 选择后菜单不关（二级面板切换用），默认 false */
  keepOpen?: boolean
  /** 悬停说明（原生 title，如技能 description） */
  title?: string
  onSelect: () => void
}

/** 点击触发；优先 side 侧展开（放不下自动翻面），点外部或 Esc 关闭 */
export const Menu = ({
  options,
  side = 'bottom',
  maxHeight,
  children,
}: {
  options: MenuOption[]
  /** 优先展开的一侧，默认向下（不改既有调用）。composer 在视口下部时传 'top'。 */
  side?: Side
  /** 浮层最大高度，超出内部滚动；不给不限高（既有调用不变）。 */
  maxHeight?: number
  children: (props: { open: boolean; toggle: () => void }) => ReactNode
}) => {
  const [open, setOpen] = useState(false)
  const close = () => setOpen(false)
  // 左侧对齐并再左移 5px，让菜单文字与触发元素图标对齐
  const { anchorRef, floatingRef, position } = useAnchoredPosition<HTMLSpanElement, HTMLDivElement>(
    open,
    { side, align: 'start', alignOffset: -5, offset: 4 }
  )
  useDismiss(open, [anchorRef, floatingRef], close)

  return (
    <>
      <span ref={anchorRef} className={styles.anchor}>
        {children({ open, toggle: () => setOpen((value) => !value) })}
      </span>
      {open
        ? createPortal(
            <div
              ref={floatingRef}
              className={styles.menu}
              style={{
                ...(position ?? undefined),
                ...(maxHeight !== undefined
                  ? { maxHeight, overflowY: 'auto' as const, overscrollBehavior: 'contain' as const }
                  : {}),
              }}
              role="menu"
            >
              {options.map((option) => (
                <div
                  key={option.key}
                  role="menuitem"
                  aria-disabled={option.disabled || undefined}
                  title={option.title}
                  className={clsx(
                    styles.option,
                    option.danger && styles.danger,
                    option.disabled && styles.disabled
                  )}
                  onClick={() => {
                    if (option.disabled) {
                      return
                    }
                    if (!option.keepOpen) {
                      setOpen(false)
                    }
                    option.onSelect()
                  }}
                >
                  <span className={styles.icon}>{option.icon}</span>
                  {option.label}
                </div>
              ))}
            </div>,
            document.body
          )
        : null}
    </>
  )
}
