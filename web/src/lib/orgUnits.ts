// ABOUTME: Typed calls for the org unit endpoints, plus the tree arithmetic every screen shares.
// ABOUTME: Structure changes go through move, never through a patched parent, because the API says so.

import { api, newIdempotencyKey } from './api'
import type { Versioned } from './api'
import type { OrgUnit, OrgUnitCreate, OrgUnitType, Placement } from './types'

export interface OrgUnitQuery {
  parent?: string
  subtree?: string
  type?: string
  includeRetired?: boolean
}

/**
 * The collection is not paginated: the whole tree is tens of rows, and the
 * server returns it in path order so every unit already follows its parent.
 * Nothing here re-sorts, because re-sorting is how that invariant gets lost.
 */
export function orgUnitsPath(query: OrgUnitQuery = {}): string {
  const params = new URLSearchParams()
  if (query.parent) params.set('parent', query.parent)
  if (query.subtree) params.set('subtree', query.subtree)
  if (query.type) params.set('type', query.type)
  if (query.includeRetired) params.set('include_retired', 'true')
  const search = params.toString()
  return search ? `/v1/org-units?${search}` : '/v1/org-units'
}

export async function listOrgUnits(path: string, signal?: AbortSignal): Promise<OrgUnit[]> {
  const response = await api.get<{ data: OrgUnit[] }>(path, signal)
  return response.data.data
}

export async function listOrgUnitTypes(signal?: AbortSignal): Promise<OrgUnitType[]> {
  const response = await api.get<{ data: OrgUnitType[] }>('/v1/org-unit-types', signal)
  return response.data.data
}

export function getOrgUnit(id: string, signal?: AbortSignal): Promise<Versioned<OrgUnit>> {
  return api.get<OrgUnit>(`/v1/org-units/${encodeURIComponent(id)}`, signal)
}

/**
 * The key is minted by the caller and held across retries, so a create that
 * times out and is tried again returns the unit already made instead of a
 * second one sitting beside it in the tree.
 */
export function createOrgUnit(
  body: OrgUnitCreate,
  idempotencyKey: string,
): Promise<Versioned<OrgUnit>> {
  return api.post<OrgUnit>('/v1/org-units', body, { idempotencyKey })
}

/**
 * Rename only. `parent_id` is deliberately not patchable: a change of parent is
 * a dated fact about where something sat, so it goes through move and leaves a
 * placement behind. Sending it here would be refused.
 */
export function renameOrgUnit(
  id: string,
  changes: { name?: string; code?: string | null },
  etag: string,
): Promise<Versioned<OrgUnit>> {
  return api.patch<OrgUnit>(`/v1/org-units/${encodeURIComponent(id)}`, changes, etag)
}

export function moveOrgUnit(
  id: string,
  body: { parent_id: string; effective_from?: string },
  etag: string,
): Promise<Versioned<OrgUnit>> {
  return api.postConditional<OrgUnit>(`/v1/org-units/${encodeURIComponent(id)}/move`, body, etag)
}

/** Retires the unit. The record and its history stay; it stops being current. */
export function retireOrgUnit(id: string, etag: string): Promise<unknown> {
  return api.delete(`/v1/org-units/${encodeURIComponent(id)}`, etag)
}

export async function listPlacements(
  id: string,
  options: { includeSuperseded?: boolean } = {},
  signal?: AbortSignal,
): Promise<Placement[]> {
  const suffix = options.includeSuperseded ? '?include_superseded=true' : ''
  const response = await api.get<{ data: Placement[] }>(
    `/v1/org-units/${encodeURIComponent(id)}/placements${suffix}`,
    signal,
  )
  return response.data.data
}

export { newIdempotencyKey }

/* --------------------------------------------------------------------------
   Tree arithmetic. All of it reads `path`, which is a slash-delimited,
   slash-terminated list of ids. Because every id is the same length and the
   string is delimited at both ends, a prefix test on `path` is an exact
   ancestor test -- no id can be a prefix of another.
   -------------------------------------------------------------------------- */

export function pathIds(unit: OrgUnit): string[] {
  return unit.path.split('/').filter(Boolean)
}

/** The units above this one, outermost first. Missing ids are simply skipped. */
export function ancestorsOf(unit: OrgUnit, units: OrgUnit[]): OrgUnit[] {
  const byId = new Map(units.map((candidate) => [candidate.id, candidate]))
  return pathIds(unit)
    .filter((id) => id !== unit.id)
    .map((id) => byId.get(id))
    .filter((found): found is OrgUnit => found !== undefined)
}

export function childrenOf(unit: OrgUnit, units: OrgUnit[]): OrgUnit[] {
  return units.filter((candidate) => candidate.parent_id === unit.id)
}

export function descendantsOf(unit: OrgUnit, units: OrgUnit[]): OrgUnit[] {
  return units.filter(
    (candidate) => candidate.id !== unit.id && candidate.path.startsWith(unit.path),
  )
}

/** True when `candidate` sits at or below `unit`. A unit is its own descendant here. */
export function isAtOrBelow(candidate: OrgUnit, unit: OrgUnit): boolean {
  return candidate.path.startsWith(unit.path)
}

export function findUnit(units: OrgUnit[], id: string | null): OrgUnit | undefined {
  return id === null ? undefined : units.find((unit) => unit.id === id)
}

/* --------------------------------------------------------------------------
   Reference data. Behaviour is read off the flags, never off a code.
   -------------------------------------------------------------------------- */

export function activeTypes(types: OrgUnitType[]): OrgUnitType[] {
  return types
    .filter((type) => type.retired_at === null)
    .sort((left, right) => left.display_order - right.display_order)
}

export function findType(types: OrgUnitType[], code: string): OrgUnitType | undefined {
  return types.find((type) => type.code === code)
}

/** The label to show for a unit. Falls back to the raw code rather than inventing one. */
export function typeLabel(types: OrgUnitType[], code: string): string {
  return findType(types, code)?.label ?? code
}

/**
 * The levels a unit may be created at directly under `parent`. In a ladder with
 * one type per depth this is a single answer, which is what lets the create
 * form derive the type from the parent instead of asking twice and then
 * checking the pair.
 */
export function childTypesOf(types: OrgUnitType[], parent: OrgUnit): OrgUnitType[] {
  const parentType = findType(types, parent.unit_type)
  if (parentType && !parentType.can_contain_units) return []
  return activeTypes(types).filter((type) => type.depth === parent.depth + 1)
}

/** Units that could hold a new child: not retired, and with a level beneath them. */
export function possibleParents(units: OrgUnit[], types: OrgUnitType[]): OrgUnit[] {
  return units.filter((unit) => unit.retired_at === null && childTypesOf(types, unit).length > 0)
}

/**
 * The units a clinic may hang off: still current, and at a level whose
 * `can_contain_clinics` says so. An area is an ancestor of markets that qualify
 * but does not qualify itself, and the server refuses one, so it is never
 * offered. Nothing here names a level -- which levels hold clinics is a row in
 * the reference data and an administrator may move it.
 */
export function possibleClinicParents(units: OrgUnit[], types: OrgUnitType[]): OrgUnit[] {
  return units.filter(
    (unit) => unit.retired_at === null && findType(types, unit.unit_type)?.can_contain_clinics === true,
  )
}

/**
 * Where a unit could move to. Same level as its current parent, able to hold
 * units, still current, and not inside the unit's own subtree -- a unit cannot
 * become its own ancestor, so that option is never offered rather than being
 * offered and refused.
 */
export function possibleNewParents(
  unit: OrgUnit,
  units: OrgUnit[],
  types: OrgUnitType[],
): OrgUnit[] {
  return units.filter(
    (candidate) =>
      candidate.id !== unit.parent_id &&
      candidate.retired_at === null &&
      candidate.depth === unit.depth - 1 &&
      !isAtOrBelow(candidate, unit) &&
      childTypesOf(types, candidate).some((type) => type.code === unit.unit_type),
  )
}
