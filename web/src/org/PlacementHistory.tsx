// ABOUTME: A unit's placement history: where it sat, from when, and what was corrected away.
// ABOUTME: A corrected row is struck through and labelled, because it is history, not truth.

import { ClockCounterClockwiseIcon, PencilLineIcon } from '@phosphor-icons/react'
import { findUnit } from '../lib/orgUnits'
import { formatDate, formatTimestamp } from '../lib/format'
import type { OrgUnit, Placement } from '../lib/types'
import { EmptyState } from '../components/EmptyState/EmptyState'
import './PlacementHistory.css'

/*
 * Two different things end a placement and they must not look alike.
 *
 * `effective_to` means the unit genuinely moved on that date: the row is true,
 * and it stopped being current. `superseded_at` means the row was wrong and has
 * been corrected: it was never true. Collapsing them into one "ended" column
 * would tell a reader auditing a reorganisation that something happened when in
 * fact somebody fixed a typo. So the correction is called out on the row, with
 * a rule through it and the word for it, and correction rows are hidden until
 * asked for.
 */

interface PlacementHistoryProps {
  placements: Placement[]
  /** The collection, so a parent id can be shown as a name. */
  units: OrgUnit[]
  /**
   * What the history belongs to, matching the API's own `subject_kind`. Only
   * the words change: a clinic is placed rather than created inside something,
   * and an empty list has no row to read the kind off.
   */
  subjectKind: 'org_unit' | 'clinic'
  includeSuperseded: boolean
  onIncludeSupersededChange: (next: boolean) => void
}

export function PlacementHistory({
  placements,
  units,
  subjectKind,
  includeSuperseded,
  onIncludeSupersededChange,
}: PlacementHistoryProps) {
  const noun = subjectKind === 'clinic' ? 'clinic' : 'unit'

  return (
    <div className="placements">
      <label className="placements-toggle">
        <input
          type="checkbox"
          checked={includeSuperseded}
          onChange={(event) => onIncludeSupersededChange(event.target.checked)}
        />
        <span>Include corrected entries</span>
      </label>

      {placements.length === 0 ? (
        <EmptyState
          icon={ClockCounterClockwiseIcon}
          title="No placements recorded"
          description={
            subjectKind === 'clinic'
              ? 'A placement is written whenever this clinic is placed or moved, so one will appear here the first time either happens.'
              : 'A placement is written whenever this unit is created or moved, so one will appear here the first time either happens.'
          }
        />
      ) : (
        <table className="placements-table">
          <caption className="visually-hidden">
            Placement history: which unit this {noun} sat inside, and for how long. The most recent
            entry is last.
          </caption>
          <thead>
            <tr>
              <th scope="col" className="placements-th">
                Inside
              </th>
              <th scope="col" className="placements-th">
                From
              </th>
              <th scope="col" className="placements-th">
                Until
              </th>
              <th scope="col" className="placements-th">
                Recorded
              </th>
            </tr>
          </thead>
          <tbody>
            {placements.map((placement) => {
              const parent = findUnit(units, placement.parent_id)
              const corrected = placement.superseded_at !== null

              return (
                <tr
                  key={placement.id}
                  className={corrected ? 'placements-row placements-row-corrected' : 'placements-row'}
                >
                  <th scope="row" className="placements-cell placements-cell-parent">
                    <span className="placements-parent-name">
                      {parent ? parent.name : 'The top of the organization'}
                    </span>
                    {corrected ? (
                      <span className="placements-corrected">
                        <PencilLineIcon size={13} weight="bold" aria-hidden="true" />
                        <span>Corrected {formatDate(dayOf(placement.superseded_at))}</span>
                      </span>
                    ) : null}
                  </th>
                  <td className="placements-cell data">{formatDate(placement.effective_from)}</td>
                  <td className="placements-cell data">
                    {placement.effective_to ? (
                      formatDate(placement.effective_to)
                    ) : (
                      <span className="placements-current">Still here</span>
                    )}
                  </td>
                  <td className="placements-cell placements-cell-recorded">
                    {formatTimestamp(placement.recorded_at)}
                  </td>
                </tr>
              )
            })}
          </tbody>
        </table>
      )}
    </div>
  )
}

/** `superseded_at` is an instant; the correction is only interesting to the day. */
function dayOf(instant: string | null): string | null {
  return instant === null ? null : (instant.split('T')[0] ?? null)
}
