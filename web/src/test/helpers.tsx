// ABOUTME: Test fixtures and a fetch router, so tests exercise the real api client.
// ABOUTME: Mocking happens at the network boundary; nothing inside api.ts is stubbed.

import { render, screen } from '@testing-library/react'
import { MemoryRouter, useLocation } from 'react-router-dom'
import { vi } from 'vitest'
import { App } from '../app/App'
import type {
  Clinic,
  ClinicStatus,
  OrgUnit,
  OrgUnitType,
  Placement,
  User,
} from '../lib/types'

export interface RecordedCall {
  url: string
  method: string
  headers: Headers
  body: unknown
}

export interface Route {
  method?: string
  /** Matched against the path, ignoring the query string unless the pattern has one. */
  path: string | RegExp
  respond: (call: RecordedCall) => Response | Promise<Response>
}

export interface FetchMock {
  calls: RecordedCall[]
  callsTo: (pattern: string | RegExp, method?: string) => RecordedCall[]
}

export function mockFetch(routes: Route[]): FetchMock {
  const calls: RecordedCall[] = []

  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
      const url = typeof input === 'string' ? input : input.toString()
      const method = (init?.method ?? 'GET').toUpperCase()
      const headers = new Headers(init?.headers)
      const raw = init?.body
      const body = typeof raw === 'string' && raw.length > 0 ? JSON.parse(raw) : undefined

      const call: RecordedCall = { url, method, headers, body }
      calls.push(call)

      const route = routes.find(
        (candidate) =>
          (candidate.method ?? 'GET').toUpperCase() === method && matches(candidate.path, url),
      )

      if (!route) {
        throw new Error(`No test route for ${method} ${url}`)
      }

      return route.respond(call)
    }),
  )

  return {
    calls,
    callsTo: (pattern, method = 'GET') =>
      calls.filter((call) => call.method === method.toUpperCase() && matches(pattern, call.url)),
  }
}

function matches(pattern: string | RegExp, url: string): boolean {
  if (pattern instanceof RegExp) return pattern.test(url)
  const path = url.split('?')[0] ?? url
  return pattern.includes('?') ? url === pattern : path === pattern
}

export function jsonResponse(
  data: unknown,
  init: { status?: number; headers?: Record<string, string> } = {},
): Response {
  return new Response(JSON.stringify(data), {
    status: init.status ?? 200,
    headers: { 'Content-Type': 'application/json', ...init.headers },
  })
}

export function problemResponse(
  problem: {
    type: string
    title: string
    status: number
    detail?: string
    errors?: { pointer: string; detail: string }[]
  },
  headers: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(problem), {
    status: problem.status,
    headers: { 'Content-Type': 'application/problem+json', ...headers },
  })
}

export function emptyResponse(status = 204): Response {
  return new Response(null, { status })
}

export function renderApp(route = '/') {
  return render(
    <MemoryRouter initialEntries={[route]}>
      <App />
      <LocationProbe />
    </MemoryRouter>,
  )
}

/*
 * The router under test is a MemoryRouter, so window.location says nothing about
 * where the app thinks it is. This renders the router's own idea of the URL into
 * the tree, which is what a test asserting "the filter is linkable" has to read.
 * It is inert: no role, no focus, nothing an assertion about the app can see.
 */
function LocationProbe() {
  const location = useLocation()
  return (
    <span data-testid="app-location" hidden>
      {`${location.pathname}${location.search}`}
    </span>
  )
}

/** Where the app currently is, path and query, as the router holds it. */
export function currentLocation(): string {
  return screen.getByTestId('app-location').textContent ?? ''
}

/* --------------------------------------------------------------------------
   Fixtures. Names and numbers are plausible clinic records, not placeholders.
   -------------------------------------------------------------------------- */

export const STATUSES: ClinicStatus[] = [
  {
    code: 'planned',
    label: 'Planned',
    description: 'Signed or under construction. Not yet serving clients.',
    display_order: 10,
    is_operational: false,
    counts_toward_capacity: false,
    requires_open_date: false,
    requires_close_date: false,
    retired_at: null,
  },
  {
    code: 'open',
    label: 'Open',
    description: 'Serving clients.',
    display_order: 20,
    is_operational: true,
    counts_toward_capacity: true,
    requires_open_date: true,
    requires_close_date: false,
    retired_at: null,
  },
  {
    code: 'temporarily_closed',
    label: 'Temporarily Closed',
    description: 'Not serving clients but expected to reopen.',
    display_order: 30,
    is_operational: false,
    counts_toward_capacity: true,
    requires_open_date: true,
    requires_close_date: false,
    retired_at: null,
  },
  {
    code: 'closed',
    label: 'Closed',
    description: 'Permanently closed.',
    display_order: 40,
    is_operational: false,
    counts_toward_capacity: false,
    requires_open_date: true,
    requires_close_date: true,
    retired_at: null,
  },
]

const CAPABILITY_KEYS = [
  'can_read_clinics',
  'can_write_clinics',
  'can_delete_clinics',
  'can_read_clients',
  'can_write_clients',
  'can_read_phi',
  'can_manage_users',
  'can_view_audit_log',
  'can_export_data',
  'can_read_org_units',
  'can_manage_org_units',
  'can_move_clinics',
  'can_assign_scopes',
] as const

function capabilities(granted: string[]): Record<string, boolean> {
  return Object.fromEntries(CAPABILITY_KEYS.map((key) => [key, granted.includes(key)]))
}

export const ADMINISTRATOR: User = {
  id: '0192a000-0000-7000-8000-000000000001',
  email: 'r.okafor@clinics.example',
  full_name: 'Rachel Okafor',
  role: 'administrator',
  role_label: 'Administrator',
  must_change_password: false,
  capabilities: capabilities([...CAPABILITY_KEYS]),
}

export const COORDINATOR: User = {
  id: '0192a000-0000-7000-8000-000000000002',
  email: 'd.mwangi@clinics.example',
  full_name: 'Deborah Mwangi',
  role: 'coordinator',
  role_label: 'Care Coordinator',
  must_change_password: false,
  // The seeded roles grant can_move_clinics wherever can_write_clinics is
  // granted, and can_read_org_units wherever can_read_clinics is: a clinic
  // screen cannot say where its rows belong without the tree.
  capabilities: capabilities([
    'can_read_clinics',
    'can_write_clinics',
    'can_read_clients',
    'can_write_clients',
    'can_read_org_units',
    'can_move_clinics',
  ]),
}

export const VIEWER: User = {
  id: '0192a000-0000-7000-8000-000000000003',
  email: 'p.lindqvist@clinics.example',
  full_name: 'Petra Lindqvist',
  role: 'viewer',
  role_label: 'Viewer',
  must_change_password: false,
  // Reads the organization but cannot change it, which is the pairing the write
  // affordances have to be gated against.
  capabilities: capabilities(['can_read_clinics', 'can_read_org_units']),
}

export function makeClinic(overrides: Partial<Clinic> = {}): Clinic {
  return {
    id: '0192b000-0000-7000-8000-000000000001',
    name: 'Cedar Park Center',
    status: 'open',
    npi: '1245319599',
    cost_center: 'TX-0142',
    capacity: 48,
    time_zone: 'America/Chicago',
    addr_line1: '1900 Whitestone Boulevard',
    addr_line2: 'Suite 210',
    addr_locality: 'Cedar Park',
    addr_region: 'TX',
    addr_postal_code: '78613',
    addr_country: 'US',
    latitude: 30.5052,
    longitude: -97.8203,
    phone: '+15125550101',
    fax: null,
    email: 'cedarpark@clinics.example',
    hours: [{ day: 'monday', opens: '08:00', closes: '17:30' }],
    opened_on: '2024-03-04',
    closed_on: null,
    // A market. The API places every clinic under a level whose
    // can_contain_clinics is true, and answers null only while it is unplaced.
    org_unit_id: HOUSTON_ID,
    created_at: '2024-03-01T15:04:05Z',
    updated_at: '2026-08-01T11:22:33Z',
    version: 7,
    ...overrides,
  }
}

/*
 * The requests every signed-in screen makes before it can render.
 *
 * `/v1/me` answers with the user at the TOP LEVEL, not wrapped in { user }.
 * Verified against the running API. This wrapped it once, and because the
 * client unwrapped the same imaginary envelope, the whole suite agreed with
 * itself and stayed green while every capability check in the real app
 * answered false. A mock is only evidence if it matches what the server sends.
 */
export function baseRoutes(user: User, statuses: ClinicStatus[] = STATUSES): Route[] {
  return [
    { path: '/v1/me', respond: () => jsonResponse(user) },
    { path: '/v1/clinic-statuses', respond: () => jsonResponse({ data: statuses }) },
  ]
}

/* --------------------------------------------------------------------------
   Organization fixtures.

   Every field here was copied from a real response of the running API, checked
   with curl: the collection is wrapped in { data }, a member is not wrapped at
   all, `path` is ids with a leading and trailing slash, `code` is null when
   absent, and the ETag on a member is the bare version number in quotes. The
   levels come from GET /v1/org-unit-types verbatim, including the flags the UI
   derives its behaviour from.
   -------------------------------------------------------------------------- */

export const ORG_UNIT_TYPES: OrgUnitType[] = [
  {
    code: 'organization',
    label: 'Organization',
    description: 'The operator itself. Exactly one, and the root of everything below it.',
    display_order: 10,
    depth: 0,
    is_root: true,
    requires_parent: false,
    can_contain_units: true,
    can_contain_clinics: false,
    allows_leader: true,
    counts_toward_rollup: true,
    is_scope_assignable: true,
    retired_at: null,
  },
  {
    code: 'area',
    label: 'Area',
    description: 'A group of markets, usually a multi-state region with its own leadership.',
    display_order: 20,
    depth: 1,
    is_root: false,
    requires_parent: true,
    can_contain_units: true,
    can_contain_clinics: false,
    allows_leader: true,
    counts_toward_rollup: true,
    is_scope_assignable: true,
    retired_at: null,
  },
  {
    code: 'market',
    label: 'Market',
    description: 'A metro or sub-region. Clinics hang directly off a market.',
    display_order: 30,
    depth: 2,
    is_root: false,
    requires_parent: true,
    can_contain_units: false,
    can_contain_clinics: true,
    allows_leader: true,
    counts_toward_rollup: true,
    is_scope_assignable: true,
    retired_at: null,
  },
]

export const ROOT_ID = '0192c000-0000-7000-8000-000000000001'
export const GULF_COAST_ID = '0192c000-0000-7000-8000-000000000002'
export const MOUNTAIN_WEST_ID = '0192c000-0000-7000-8000-000000000003'
export const HOUSTON_ID = '0192c000-0000-7000-8000-000000000004'
export const NEW_ORLEANS_ID = '0192c000-0000-7000-8000-000000000005'
export const DENVER_ID = '0192c000-0000-7000-8000-000000000006'

export function makeOrgUnit(overrides: Partial<OrgUnit> = {}): OrgUnit {
  return {
    id: HOUSTON_ID,
    unit_type: 'market',
    name: 'Houston',
    code: 'HOU',
    parent_id: GULF_COAST_ID,
    path: `/${ROOT_ID}/${GULF_COAST_ID}/${HOUSTON_ID}/`,
    depth: 2,
    is_root: false,
    retired_at: null,
    created_at: '2026-02-11T09:14:02Z',
    updated_at: '2026-06-18T16:40:11Z',
    version: 3,
    ...overrides,
  }
}

/**
 * The tree the organization tests read, in the order the server returns it:
 * sorted by path, so every unit follows the one it belongs to.
 */
export const ORG_UNITS: OrgUnit[] = [
  makeOrgUnit({
    id: ROOT_ID,
    unit_type: 'organization',
    name: 'Crescendo',
    code: null,
    parent_id: null,
    path: `/${ROOT_ID}/`,
    depth: 0,
    is_root: true,
    created_at: '2026-01-06T08:00:00Z',
    updated_at: '2026-01-06T08:00:00Z',
    version: 1,
  }),
  makeOrgUnit({
    id: GULF_COAST_ID,
    unit_type: 'area',
    name: 'Gulf Coast',
    code: 'GC',
    parent_id: ROOT_ID,
    path: `/${ROOT_ID}/${GULF_COAST_ID}/`,
    depth: 1,
    is_root: false,
    created_at: '2026-01-20T10:30:00Z',
    updated_at: '2026-05-02T12:00:00Z',
    version: 2,
  }),
  makeOrgUnit({
    id: HOUSTON_ID,
    path: `/${ROOT_ID}/${GULF_COAST_ID}/${HOUSTON_ID}/`,
  }),
  makeOrgUnit({
    id: NEW_ORLEANS_ID,
    name: 'New Orleans',
    code: null,
    parent_id: GULF_COAST_ID,
    path: `/${ROOT_ID}/${GULF_COAST_ID}/${NEW_ORLEANS_ID}/`,
    created_at: '2026-03-02T11:05:00Z',
    updated_at: '2026-03-02T11:05:00Z',
    version: 1,
  }),
  makeOrgUnit({
    id: MOUNTAIN_WEST_ID,
    unit_type: 'area',
    name: 'Mountain West',
    code: 'MW',
    parent_id: ROOT_ID,
    path: `/${ROOT_ID}/${MOUNTAIN_WEST_ID}/`,
    depth: 1,
    is_root: false,
    created_at: '2026-01-20T10:32:00Z',
    updated_at: '2026-01-20T10:32:00Z',
    version: 1,
  }),
  makeOrgUnit({
    id: DENVER_ID,
    name: 'Denver',
    code: 'DEN',
    parent_id: MOUNTAIN_WEST_ID,
    path: `/${ROOT_ID}/${MOUNTAIN_WEST_ID}/${DENVER_ID}/`,
    created_at: '2026-04-14T14:22:00Z',
    updated_at: '2026-04-14T14:22:00Z',
    version: 1,
  }),
]

export function makePlacement(overrides: Partial<Placement> = {}): Placement {
  return {
    id: '0192d000-0000-7000-8000-000000000001',
    subject_kind: 'org_unit',
    subject_id: HOUSTON_ID,
    parent_id: GULF_COAST_ID,
    effective_from: '2026-02-11',
    effective_to: null,
    recorded_at: '2026-02-11T09:14:02Z',
    recorded_by: ADMINISTRATOR.id,
    superseded_at: null,
    superseded_by: null,
    note: null,
    ...overrides,
  }
}

/**
 * A clinic's placement row. Copied from a real response: `subject_kind` is
 * "clinic", `parent_id` is the market, and `recorded_by` is null on the rows the
 * backfill wrote when the hierarchy was introduced -- a person did not record
 * them, so there is no id to put there.
 */
export function makeClinicPlacement(overrides: Partial<Placement> = {}): Placement {
  return {
    id: '0192d000-0000-7000-8000-0000000000c1',
    subject_kind: 'clinic',
    subject_id: '0192b000-0000-7000-8000-000000000001',
    parent_id: HOUSTON_ID,
    effective_from: '2024-03-04',
    effective_to: null,
    recorded_at: '2026-08-16T18:19:00Z',
    recorded_by: null,
    superseded_at: null,
    superseded_by: null,
    note: 'assigned by address when the hierarchy was introduced',
    ...overrides,
  }
}

/** The requests every organization screen makes before it can render. */
export function orgRoutes(
  units: OrgUnit[] = ORG_UNITS,
  types: OrgUnitType[] = ORG_UNIT_TYPES,
): Route[] {
  return [
    { path: '/v1/org-unit-types', respond: () => jsonResponse({ data: types }) },
    { path: '/v1/org-units', respond: () => jsonResponse({ data: units }) },
  ]
}
