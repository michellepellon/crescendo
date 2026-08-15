// ABOUTME: Test fixtures and a fetch router, so tests exercise the real api client.
// ABOUTME: Mocking happens at the network boundary; nothing inside api.ts is stubbed.

import { render } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { vi } from 'vitest'
import { App } from '../app/App'
import type { Clinic, ClinicStatus, User } from '../lib/types'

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
    </MemoryRouter>,
  )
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
  capabilities: capabilities([
    'can_read_clinics',
    'can_write_clinics',
    'can_read_clients',
    'can_write_clients',
  ]),
}

export const VIEWER: User = {
  id: '0192a000-0000-7000-8000-000000000003',
  email: 'p.lindqvist@clinics.example',
  full_name: 'Petra Lindqvist',
  role: 'viewer',
  role_label: 'Viewer',
  must_change_password: false,
  capabilities: capabilities(['can_read_clinics']),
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
