// ABOUTME: The one badge for a retired unit, so retirement looks the same everywhere it appears.
// ABOUTME: Carries an icon and the word, never the tint on its own.

import { ArchiveIcon } from '@phosphor-icons/react'
import './RetiredMark.css'

export function RetiredMark({ size = 'small' }: { size?: 'small' | 'medium' }) {
  return (
    <span className={`retired-mark retired-mark-${size}`}>
      <ArchiveIcon size={size === 'small' ? 13 : 15} weight="bold" aria-hidden="true" />
      <span>Retired</span>
    </span>
  )
}
