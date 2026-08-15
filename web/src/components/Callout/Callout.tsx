// ABOUTME: An inline message block for errors, warnings and confirmations.
// ABOUTME: Always carries an icon and a heading, so the tone never rests on hue alone.

import type { ReactNode } from 'react'
import {
  CheckCircleIcon,
  InfoIcon,
  WarningCircleIcon,
  WarningIcon,
} from '@phosphor-icons/react'
import type { Icon } from '@phosphor-icons/react'
import './Callout.css'

export type CalloutTone = 'info' | 'success' | 'warning' | 'danger'

const GLYPHS: Record<CalloutTone, Icon> = {
  info: InfoIcon,
  success: CheckCircleIcon,
  warning: WarningIcon,
  danger: WarningCircleIcon,
}

interface CalloutProps {
  tone?: CalloutTone
  title: string
  children?: ReactNode
  /** A single next step, when there is one worth offering. */
  action?: ReactNode
  /**
   * Errors that arrive after a user action are announced. Content that is
   * present on first render is not, because a page that talks on arrival is
   * noise rather than help.
   */
  live?: boolean
}

export function Callout({ tone = 'info', title, children, action, live = false }: CalloutProps) {
  const Glyph = GLYPHS[tone]

  return (
    <div
      className={`callout callout-${tone}`}
      role={live ? 'alert' : undefined}
      aria-live={live ? 'assertive' : undefined}
    >
      <Glyph size={18} weight="bold" aria-hidden="true" className="callout-glyph" />
      <div className="callout-body">
        <p className="callout-title">{title}</p>
        {children ? <div className="callout-text">{children}</div> : null}
        {action ? <div className="callout-action">{action}</div> : null}
      </div>
    </div>
  )
}
