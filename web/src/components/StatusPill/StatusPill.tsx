// ABOUTME: A clinic's status as a bordered pill carrying an icon and the reference-data label.
// ABOUTME: Shape and text carry the state; hue only reinforces it.

import { CheckCircleIcon, ClockIcon, PauseCircleIcon, ProhibitIcon } from '@phosphor-icons/react'
import type { Icon } from '@phosphor-icons/react'
import type { ClinicStatus } from '../../lib/types'
import './StatusPill.css'

type Tone = 'ok' | 'warn' | 'danger' | 'neutral'

/*
 * The tone and the icon are derived from what the status reference data says
 * the status means, never from its code. An administrator can add a status
 * tomorrow and it will present sensibly without a release here.
 */
function appearance(status: ClinicStatus): { tone: Tone; Glyph: Icon } {
  if (status.is_operational) return { tone: 'ok', Glyph: CheckCircleIcon }
  if (status.requires_close_date) return { tone: 'danger', Glyph: ProhibitIcon }
  // Has been open before but is not open now.
  if (status.requires_open_date) return { tone: 'warn', Glyph: PauseCircleIcon }
  // Never opened yet.
  return { tone: 'neutral', Glyph: ClockIcon }
}

interface StatusPillProps {
  status: ClinicStatus | undefined
  /** The raw code, shown when the reference data has no entry for it. */
  fallbackCode: string
}

export function StatusPill({ status, fallbackCode }: StatusPillProps) {
  if (!status) {
    // A code the reference data does not describe. Showing it verbatim is more
    // honest than inventing a label, and it tells support exactly what to chase.
    return (
      <span className="status-pill status-pill-neutral">
        <ClockIcon size={14} weight="bold" aria-hidden="true" />
        <span className="data">{fallbackCode}</span>
      </span>
    )
  }

  const { tone, Glyph } = appearance(status)

  return (
    <span className={`status-pill status-pill-${tone}`}>
      <Glyph size={14} weight="bold" aria-hidden="true" />
      <span>{status.label}</span>
    </span>
  )
}
