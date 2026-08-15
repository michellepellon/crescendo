// ABOUTME: What a screen shows when there is genuinely nothing to show.
// ABOUTME: Always says how to change that, because "No results" on its own is a dead end.

import type { ReactNode } from 'react'
import type { Icon } from '@phosphor-icons/react'
import './EmptyState.css'

interface EmptyStateProps {
  icon: Icon
  title: string
  description: string
  action?: ReactNode
}

export function EmptyState({ icon: Glyph, title, description, action }: EmptyStateProps) {
  return (
    <div className="empty-state">
      <Glyph size={28} weight="bold" aria-hidden="true" className="empty-state-glyph" />
      <p className="empty-state-title">{title}</p>
      <p className="empty-state-description">{description}</p>
      {action ? <div className="empty-state-action">{action}</div> : null}
    </div>
  )
}
