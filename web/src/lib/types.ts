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
