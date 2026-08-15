// ABOUTME: Pins the wire shape of the session calls against the real API's contract.
// ABOUTME: Exists because a mock once encoded the wrong shape and the suite stayed green.

import { afterEach, describe, expect, it, vi } from 'vitest'
import { fetchCurrentUser, signIn } from './auth'

/*
 * These fixtures are copied from an actual response:
 *
 *   curl -b jar https://api.crescendoaba.com/v1/me
 *
 * That matters. The bug this file exists for was a client reading
 * `response.data.user` when the API sends the user at the top level. Every
 * capability check therefore answered false and the app rendered read-only for
 * an administrator, while 72 tests passed -- because the mocks wrapped the user
 * the same wrong way the client unwrapped it.
 *
 * A mock is only evidence if it matches what the server actually sends, so the
 * shape below is transcribed rather than invented, and these tests assert the
 * client does no unwrapping at all.
 */
const REAL_ME_RESPONSE = {
  id: '01a00753-3678-73ef-b4f8-e81db0b38253',
  email: 'administrator@crescendoaba.example',
  full_name: 'Dev Administrator',
  role: 'administrator',
  role_label: 'Administrator',
  must_change_password: false,
  last_sign_in_at: '2026-08-15T21:51:17Z',
  capabilities: {
    can_read_clinics: true,
    can_write_clinics: true,
    can_delete_clinics: true,
    can_read_clients: true,
    can_write_clients: true,
    can_read_phi: true,
    can_manage_users: true,
    can_view_audit_log: true,
    can_export_data: true,
  },
}

function respondWith(body: unknown, status = 200) {
  return vi.fn().mockResolvedValue(
    new Response(JSON.stringify(body), {
      status,
      headers: { 'Content-Type': 'application/json' },
    }),
  )
}

afterEach(() => {
  vi.unstubAllGlobals()
})

describe('session calls', () => {
  it('signIn returns the user exactly as the API sends it', async () => {
    vi.stubGlobal('fetch', respondWith(REAL_ME_RESPONSE, 201))

    const user = await signIn('administrator@crescendoaba.example', 'development-only-password')

    expect(user).toEqual(REAL_ME_RESPONSE)
  })

  // The symptom the bug actually produced. An undefined user is not obviously
  // broken anywhere: it flows into capability checks that answer false, and the
  // app quietly loses every write affordance.
  it('signIn surfaces capabilities rather than undefined', async () => {
    vi.stubGlobal('fetch', respondWith(REAL_ME_RESPONSE, 201))

    const user = await signIn('administrator@crescendoaba.example', 'development-only-password')

    expect(user).toBeDefined()
    expect(user.capabilities.can_write_clinics).toBe(true)
  })

  it('fetchCurrentUser returns the user exactly as the API sends it', async () => {
    vi.stubGlobal('fetch', respondWith(REAL_ME_RESPONSE))

    expect(await fetchCurrentUser()).toEqual(REAL_ME_RESPONSE)
  })

  // If the API ever does start wrapping, this fails rather than silently
  // producing an undefined user again.
  it('does not unwrap a { user } envelope, because the API does not send one', async () => {
    vi.stubGlobal('fetch', respondWith({ user: REAL_ME_RESPONSE }))

    const received = await fetchCurrentUser()

    expect(received).not.toEqual(REAL_ME_RESPONSE)
    expect((received as unknown as { user: unknown }).user).toEqual(REAL_ME_RESPONSE)
  })

  it('sends no Authorization header, because the session is a cookie', async () => {
    const fetchMock = respondWith(REAL_ME_RESPONSE)
    vi.stubGlobal('fetch', fetchMock)

    await fetchCurrentUser()

    const [, init] = fetchMock.mock.calls[0] as [string, RequestInit]
    expect(init.headers).not.toHaveProperty('Authorization')
    expect(init.credentials).toBe('same-origin')
  })
})
