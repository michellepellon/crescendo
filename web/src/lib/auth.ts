// ABOUTME: Sign in, sign out and current-user calls for the cookie session.
// ABOUTME: No token is stored or read here; the browser carries the session itself.

import { api } from './api'
import type { User } from './types'

/*
 * The API sends the user object at the top level, not wrapped in { user }.
 * That is consistent with every other member resource here -- a clinic arrives
 * unwrapped too, and only collections carry a `data` envelope.
 *
 * This read `response.data.user` once, which is `undefined`, so every
 * capability check answered false and the whole app rendered read-only. The
 * mocks in the tests wrapped it the same way, so the suite stayed green while
 * the app was broken. See the shape test in SignIn.test.tsx.
 */
export async function signIn(email: string, password: string): Promise<User> {
  const response = await api.post<User>('/v1/auth/session', { email, password })
  return response.data
}

export async function signOut(): Promise<void> {
  await api.delete('/v1/auth/session', '')
}

export async function fetchCurrentUser(signal?: AbortSignal): Promise<User> {
  const response = await api.get<User>('/v1/me', signal)
  return response.data
}
