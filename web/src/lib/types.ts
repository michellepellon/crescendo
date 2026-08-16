// ABOUTME: The shapes the API returns, written out so the screens agree on one vocabulary.
// ABOUTME: Field names match the JSON exactly; nothing is renamed on the way in.

/**
 * Reference data from GET /v1/clinic-statuses. The codes are configuration, not
 * a fixed enum, so nothing in the UI may hardcode "open" or "Temporarily Closed".
 * A status added by an administrator has to appear here without a client release.
 */
export interface ClinicStatus {
  code: string
  label: string
  description: string | null
  display_order: number
  is_operational: boolean
  counts_toward_capacity: boolean
  requires_open_date: boolean
  requires_close_date: boolean
  retired_at: string | null
}

/**
 * Reference data from GET /v1/org-unit-types. The ladder of levels is
 * configuration in exactly the way clinic statuses are, so no screen may name a
 * level: labels come from `label` and behaviour comes from the flags. `depth`
 * fixes where a level sits, which is what makes an invalid parent a thing the
 * UI can refuse to offer rather than a thing it has to validate.
 */
export interface OrgUnitType {
  code: string
  label: string
  description: string | null
  display_order: number
  depth: number
  is_root: boolean
  requires_parent: boolean
  can_contain_units: boolean
  can_contain_clinics: boolean
  allows_leader: boolean
  counts_toward_rollup: boolean
  is_scope_assignable: boolean
  retired_at: string | null
}

export interface OrgUnit {
  id: string
  unit_type: string
  name: string
  code: string | null
  parent_id: string | null
  /**
   * Ancestor ids including this one, slash-delimited and slash-terminated:
   * "/orgId/areaId/marketId/". Ids, not names, so a breadcrumb is resolved
   * against the collection rather than read straight out of the string.
   */
  path: string
  depth: number
  is_root: boolean
  retired_at: string | null
  created_at: string
  updated_at: string
  version: number
}

/** What a create sends. The server owns everything derived from the parent. */
export interface OrgUnitCreate {
  unit_type: string
  name: string
  code?: string | null
  parent_id: string | null
  effective_from?: string | null
}

/**
 * One row of a unit's placement history: which parent it sat under, from when,
 * and whether the row was later corrected away. Moves and retirement both leave
 * the history intact, which is the whole reason placements exist as records
 * rather than as a parent column that gets overwritten.
 */
export interface Placement {
  id: string
  subject_kind: string
  subject_id: string
  parent_id: string | null
  effective_from: string
  effective_to: string | null
  recorded_at: string
  /** Null on a row the system wrote itself, such as a placement backfilled from an address. */
  recorded_by: string | null
  /** Set when this row was a mistake that has been corrected, not when it ended. */
  superseded_at: string | null
  superseded_by: string | null
  note: string | null
}

export interface ClinicHours {
  day: DayOfWeek
  opens: string
  closes: string
}

export const DAYS_OF_WEEK = [
  'monday',
  'tuesday',
  'wednesday',
  'thursday',
  'friday',
  'saturday',
  'sunday',
] as const

export type DayOfWeek = (typeof DAYS_OF_WEEK)[number]

export interface Clinic {
  id: string
  name: string
  status: string
  npi: string | null
  cost_center: string | null
  capacity: number
  time_zone: string
  addr_line1: string
  addr_line2: string | null
  addr_locality: string
  addr_region: string
  addr_postal_code: string
  addr_country: string
  latitude: number | null
  longitude: number | null
  phone: string
  fax: string | null
  email: string | null
  hours: ClinicHours[]
  opened_on: string | null
  closed_on: string | null
  /**
   * The unit the clinic hangs off, or null while it is unplaced. Read-only: it
   * is a cache of the open row in the placement record, so the move endpoint is
   * the only thing that writes it and a write that carries it is refused.
   */
  org_unit_id: string | null
  created_at: string
  updated_at: string
  version: number
}

/**
 * What a write sends. The server owns id, created_at, updated_at and version and
 * answers 422 if any of them arrive in a body, so they are absent by type.
 */
export interface ClinicWrite {
  name: string
  status: string
  npi: string | null
  cost_center: string | null
  capacity: number | null
  time_zone: string
  addr_line1: string
  addr_line2: string | null
  addr_locality: string
  addr_region: string
  addr_postal_code: string
  addr_country: string
  latitude: number | null
  longitude: number | null
  phone: string
  fax: string | null
  email: string | null
  hours: ClinicHours[]
  opened_on: string | null
  closed_on: string | null
}

/**
 * Capabilities are open-ended: the server derives them from every `can_` column
 * on the role, so a new one can appear without a client release. Read them by
 * key, never destructure the whole object.
 */
export type Capabilities = Record<string, boolean>

export interface User {
  id: string
  email: string
  full_name: string
  role: string
  role_label: string
  must_change_password: boolean
  capabilities: Capabilities
}

export function can(user: User | null, capability: string): boolean {
  return user?.capabilities?.[capability] === true
}
