// ABOUTME: The tree arithmetic every organization screen leans on: ancestors, subtrees, legal parents.
// ABOUTME: Includes a four-level ladder, because the guards that matter only bite below three.

import { describe, expect, it } from 'vitest'
import {
  ancestorsOf,
  childTypesOf,
  childrenOf,
  descendantsOf,
  isAtOrBelow,
  possibleClinicParents,
  possibleNewParents,
  possibleParents,
  orgUnitsPath,
} from './orgUnits'
import type { OrgUnit, OrgUnitType } from './types'
import {
  DENVER_ID,
  GULF_COAST_ID,
  HOUSTON_ID,
  MOUNTAIN_WEST_ID,
  NEW_ORLEANS_ID,
  ORG_UNITS,
  ORG_UNIT_TYPES,
  ROOT_ID,
} from '../test/helpers'

function unit(id: string): OrgUnit {
  const found = ORG_UNITS.find((candidate) => candidate.id === id)
  if (!found) throw new Error(`no fixture for ${id}`)
  return found
}

describe('reading the path', () => {
  it('resolves the ids in a path into the units above, outermost first', () => {
    expect(ancestorsOf(unit(HOUSTON_ID), ORG_UNITS).map((one) => one.name)).toEqual([
      'Crescendo',
      'Gulf Coast',
    ])
    expect(ancestorsOf(unit(ROOT_ID), ORG_UNITS)).toEqual([])
  })

  it('counts a whole subtree, not just the direct children', () => {
    expect(descendantsOf(unit(ROOT_ID), ORG_UNITS)).toHaveLength(5)
    expect(descendantsOf(unit(GULF_COAST_ID), ORG_UNITS).map((one) => one.name)).toEqual([
      'Houston',
      'New Orleans',
    ])
    expect(descendantsOf(unit(DENVER_ID), ORG_UNITS)).toEqual([])
  })

  it('keeps direct children separate from everything below', () => {
    expect(childrenOf(unit(ROOT_ID), ORG_UNITS).map((one) => one.name)).toEqual([
      'Gulf Coast',
      'Mountain West',
    ])
  })

  it('reads a prefix of the path as an ancestor test in both directions', () => {
    expect(isAtOrBelow(unit(HOUSTON_ID), unit(GULF_COAST_ID))).toBe(true)
    expect(isAtOrBelow(unit(GULF_COAST_ID), unit(HOUSTON_ID))).toBe(false)
    expect(isAtOrBelow(unit(HOUSTON_ID), unit(MOUNTAIN_WEST_ID))).toBe(false)
    // A unit counts as at-or-below itself, which is what makes it an illegal
    // destination for its own move.
    expect(isAtOrBelow(unit(HOUSTON_ID), unit(HOUSTON_ID))).toBe(true)
  })
})

describe('where a unit may go', () => {
  it('offers as parents only the units with a level beneath them', () => {
    const names = possibleParents(ORG_UNITS, ORG_UNIT_TYPES).map((one) => one.name)
    // Markets cannot contain units, so none of them are offered.
    expect(names).toEqual(['Crescendo', 'Gulf Coast', 'Mountain West'])
  })

  it('derives the level from the parent, so the pair cannot be mismatched', () => {
    expect(childTypesOf(ORG_UNIT_TYPES, unit(ROOT_ID)).map((one) => one.code)).toEqual(['area'])
    expect(childTypesOf(ORG_UNIT_TYPES, unit(GULF_COAST_ID)).map((one) => one.code)).toEqual([
      'market',
    ])
    expect(childTypesOf(ORG_UNIT_TYPES, unit(HOUSTON_ID))).toEqual([])
  })

  it('leaves out the current parent, the wrong levels and the other leaves', () => {
    expect(possibleNewParents(unit(HOUSTON_ID), ORG_UNITS, ORG_UNIT_TYPES).map((one) => one.name)).toEqual(
      ['Mountain West'],
    )
    expect(possibleNewParents(unit(NEW_ORLEANS_ID), ORG_UNITS, ORG_UNIT_TYPES).map((one) => one.name)).toEqual(
      ['Mountain West'],
    )
    // The only unit above an area is the root it already sits in.
    expect(possibleNewParents(unit(GULF_COAST_ID), ORG_UNITS, ORG_UNIT_TYPES)).toEqual([])
  })

  /*
   * With three levels a unit can never contain something at its parent's level,
   * so the "not inside yourself" guard never fires. A four-level ladder is where
   * it starts to matter, and the guard has to hold there or a reorganisation
   * could detach a whole branch from the tree.
   */
  it('never offers a destination inside the unit being moved', () => {
    const types: OrgUnitType[] = [
      ...ORG_UNIT_TYPES,
      {
        code: 'site',
        label: 'Site',
        description: null,
        display_order: 40,
        depth: 3,
        is_root: false,
        requires_parent: true,
        can_contain_units: false,
        can_contain_clinics: true,
        allows_leader: false,
        counts_toward_rollup: true,
        is_scope_assignable: false,
        retired_at: null,
      },
    ]
    // Markets can hold sites once there is a level beneath them.
    const deepTypes = types.map((type) =>
      type.code === 'market' ? { ...type, can_contain_units: true } : type,
    )

    const siteId = '0192c000-0000-7000-8000-0000000000aa'
    const deep: OrgUnit[] = [
      ...ORG_UNITS,
      {
        id: siteId,
        unit_type: 'site',
        name: 'Westheimer',
        code: null,
        parent_id: HOUSTON_ID,
        path: `/${ROOT_ID}/${GULF_COAST_ID}/${HOUSTON_ID}/${siteId}/`,
        depth: 3,
        is_root: false,
        retired_at: null,
        created_at: '2026-05-01T00:00:00Z',
        updated_at: '2026-05-01T00:00:00Z',
        version: 1,
      },
    ]

    // A market may now move under another market. Its own subtree is excluded,
    // and so is the market it already sits under.
    const destinations = possibleNewParents(unit(HOUSTON_ID), deep, deepTypes).map((one) => one.name)
    expect(destinations).toEqual(['Mountain West'])
    expect(destinations).not.toContain('Westheimer')
  })
})

/*
 * Which units a clinic may hang off is read off can_contain_clinics, never off
 * a level's code. The API refuses an area with a message that names the level
 * because the rule lives in the reference data, and the UI has to read the same
 * row rather than encoding "market" anywhere.
 */
describe('where a clinic may go', () => {
  it('offers only the levels whose flag says they can hold clinics', () => {
    expect(possibleClinicParents(ORG_UNITS, ORG_UNIT_TYPES).map((one) => one.name)).toEqual([
      'Houston',
      'New Orleans',
      'Denver',
    ])
  })

  it('leaves out a retired unit, which cannot take anything new', () => {
    const units = ORG_UNITS.map((one) =>
      one.id === DENVER_ID ? { ...one, retired_at: '2026-07-30T10:00:00Z' } : one,
    )
    expect(possibleClinicParents(units, ORG_UNIT_TYPES).map((one) => one.name)).toEqual([
      'Houston',
      'New Orleans',
    ])
  })

  it('follows the flag when an administrator moves it to another level', () => {
    const areasHoldClinics = ORG_UNIT_TYPES.map((type) =>
      type.code === 'area'
        ? { ...type, can_contain_clinics: true }
        : type.code === 'market'
          ? { ...type, can_contain_clinics: false }
          : type,
    )
    expect(possibleClinicParents(ORG_UNITS, areasHoldClinics).map((one) => one.name)).toEqual([
      'Gulf Coast',
      'Mountain West',
    ])
  })

  it('offers nothing at all rather than guessing when the levels are unknown', () => {
    expect(possibleClinicParents(ORG_UNITS, [])).toEqual([])
  })
})

describe('building the collection URL', () => {
  it('asks the server for the filtering rather than doing it here', () => {
    expect(orgUnitsPath()).toBe('/v1/org-units')
    expect(orgUnitsPath({ includeRetired: true })).toBe('/v1/org-units?include_retired=true')
    expect(orgUnitsPath({ parent: GULF_COAST_ID })).toBe(`/v1/org-units?parent=${GULF_COAST_ID}`)
    expect(orgUnitsPath({ subtree: ROOT_ID, type: 'market' })).toBe(
      `/v1/org-units?subtree=${ROOT_ID}&type=market`,
    )
  })
})
