// ABOUTME: The organization hierarchy as a ruled table: one column per level, one row per unit.
// ABOUTME: Depth is read off a labelled column rather than guessed from an indent.

import { useMemo } from 'react'
import { Link } from 'react-router-dom'
import { descendantsOf, findUnit, typeLabel } from '../lib/orgUnits'
import { formatDay } from '../lib/format'
import type { OrgUnit, OrgUnitType } from '../lib/types'
import { RetiredMark } from './RetiredMark'
import './OrgTree.css'

/*
 * WHY THIS IS NOT AN INDENTED LIST WITH DISCLOSURE TRIANGLES
 *
 * The obvious answer to "render a tree" is a nested list you expand and
 * collapse. That shape earns its keep when the tree is deep, large, or of
 * unknown size: collapsing is how you avoid drawing ten thousand nodes.
 *
 * None of that is true here. The ladder of levels is fixed and shallow, the
 * whole collection is tens of rows, and the server already returns it in path
 * order with a depth on every row. So disclosure would buy nothing and cost
 * three things: a mode the reader has to manage, a triangle of chrome per row
 * that encodes only "there is more", and an indent that has to be measured by
 * eye to tell level two from level three.
 *
 * What replaces it is an axis. Each level gets its own column, headed with that
 * level's label straight from the reference data, and a unit's name sits in the
 * column for its own level. The indent stops being a decorative offset and
 * becomes a scale: the same horizontal position always means the same level,
 * the position is labelled at the top, and the ruled column edges are the
 * gridlines. Reading down a single column gives you every area in the company,
 * which an indented list cannot do at all.
 *
 * The rest is the question people actually arrive with. "How much sits under
 * this one" is a count with a bar beside it on one shared axis, the same small
 * multiple as the week-hours editor: same origin, same scale, one row each, so
 * a heavy branch is something you see rather than something you total up.
 * "What changed in June" is a date column you can scan.
 *
 * There is no role="tree" here on purpose. A tree widget owes the reader a
 * roving tabindex, arrow-key navigation on two axes, aria-expanded and
 * aria-level, and half of that is worse than none. A table is a structure
 * screen readers already navigate cell by cell, with column and row headers
 * doing the work aria-level would have done. The parent of each row is also
 * named in text for a reader who cannot see that the row above is its parent,
 * because adjacency is a visual signal and visual signals cannot stand alone.
 */

interface OrgTreeProps {
  /** The rows to draw, in the server's path order. */
  units: OrgUnit[]
  /** The whole collection, for counting what sits below a row. */
  all: OrgUnit[]
  types: OrgUnitType[]
  caption: string
}

interface Level {
  depth: number
  label: string
}

/*
 * A column per depth present in the data, labelled by whatever levels the
 * reference data puts at that depth. Two levels sharing a depth is unusual but
 * representable, so the label joins them rather than picking one arbitrarily.
 */
function levelsFor(units: OrgUnit[], types: OrgUnitType[]): Level[] {
  const depths = [...new Set(units.map((unit) => unit.depth))].sort((a, b) => a - b)

  return depths.map((depth) => {
    const named = types
      .filter((type) => type.depth === depth && type.retired_at === null)
      .map((type) => type.label)

    if (named.length > 0) return { depth, label: named.join(' or ') }

    // No active level at this depth: name the column after what is actually
    // sitting in it rather than showing a bare number.
    const present = [
      ...new Set(units.filter((unit) => unit.depth === depth).map((unit) => unit.unit_type)),
    ]
    return { depth, label: present.map((code) => typeLabel(types, code)).join(' or ') || 'Level' }
  })
}

export function OrgTree({ units, all, types, caption }: OrgTreeProps) {
  const levels = useMemo(() => levelsFor(units, types), [units, types])

  const below = useMemo(() => {
    const counts = new Map<string, number>()
    for (const unit of units) counts.set(unit.id, descendantsOf(unit, all).length)
    return counts
  }, [units, all])

  // One shared scale for every bar, so the widths are comparable across levels
  // rather than each row being drawn against itself.
  const widest = Math.max(...[...below.values()], 0)

  return (
    <table className="org-tree">
      <caption className="visually-hidden">{caption}</caption>

      <thead>
        <tr>
          {levels.map((level, index) => (
            <th
              key={level.depth}
              scope="col"
              className={index === 0 ? 'org-tree-th' : 'org-tree-th org-tree-th-ruled'}
              // Every level but the deepest is fixed, so the indent scale keeps
              // the same width whatever the names are, and the slack goes to the
              // column where most of the names actually live.
              style={index < levels.length - 1 ? { width: '13rem' } : undefined}
            >
              {level.label}
            </th>
          ))}
          <th scope="col" className="org-tree-th org-tree-th-ruled org-tree-th-numeric">
            Units below
          </th>
          <th scope="col" className="org-tree-th org-tree-th-ruled">
            Last changed
          </th>
        </tr>
      </thead>

      <tbody>
        {units.map((unit) => {
          const parent = findUnit(all, unit.parent_id)
          const count = below.get(unit.id) ?? 0
          const retired = unit.retired_at !== null

          return (
            <tr key={unit.id} className={retired ? 'org-tree-row org-tree-row-retired' : 'org-tree-row'}>
              {levels.map((level, index) => {
                const ruled = index === 0 ? '' : ' org-tree-cell-ruled'

                if (level.depth !== unit.depth) {
                  return <td key={level.depth} className={`org-tree-cell${ruled}`} />
                }

                return (
                  <th key={level.depth} scope="row" className={`org-tree-cell org-tree-name${ruled}`}>
                    <Link to={`/organization/${unit.id}`} className="org-tree-link">
                      {unit.name}
                    </Link>
                    {/* Sighted readers get the parent from the row above. Nobody
                        else does, so it is said in words as well. */}
                    {parent ? (
                      <span className="visually-hidden">, inside {parent.name}</span>
                    ) : null}
                    {unit.code ? <span className="org-tree-code data">{unit.code}</span> : null}
                    {retired ? (
                      <span className="org-tree-retired">
                        <RetiredMark />
                      </span>
                    ) : null}
                  </th>
                )
              })}

              <td className="org-tree-cell org-tree-cell-ruled org-tree-cell-count">
                {count > 0 ? (
                  <>
                    <span className="org-tree-count data">{count}</span>
                    {/* Decorative: the number beside it is the same fact. */}
                    <span className="org-tree-track" aria-hidden="true">
                      <span
                        className="org-tree-bar"
                        style={{ width: `${(count / Math.max(widest, 1)) * 100}%` }}
                      />
                    </span>
                  </>
                ) : (
                  <span className="org-tree-none">None</span>
                )}
              </td>

              <td className="org-tree-cell org-tree-cell-ruled org-tree-cell-changed data">
                {formatDay(unit.updated_at)}
              </td>
            </tr>
          )
        })}
      </tbody>
    </table>
  )
}
