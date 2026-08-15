// ABOUTME: Holds the signed-in user and reacts once to a session that has ended.
// ABOUTME: Nothing is persisted here; the session lives in an httpOnly cookie only.

import { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react'
import type { ReactNode } from 'react'
import { ApiError, onUnauthenticated } from '../lib/api'
import { fetchCurrentUser, signIn as postSession, signOut as deleteSession } from '../lib/auth'
import type { User } from '../lib/types'

export type AuthStatus = 'checking' | 'signed-in' | 'signed-out'

/**
 * Why the session ended, because the two cases deserve different words. Someone
 * who chose to sign out does not need an explanation; someone whose session
 * lapsed mid-sentence does.
 */
export type SignedOutReason = 'never-signed-in' | 'signed-out' | 'expired'

interface AuthContextValue {
  user: User | null
  status: AuthStatus
  reason: SignedOutReason
  signIn: (email: string, password: string) => Promise<User>
  signOut: () => Promise<void>
}

const AuthContext = createContext<AuthContextValue | null>(null)

export function AuthProvider({ children }: { children: ReactNode }) {
  const [user, setUser] = useState<User | null>(null)
  const [status, setStatus] = useState<AuthStatus>('checking')
  const [reason, setReason] = useState<SignedOutReason>('never-signed-in')

  // One probe on load tells us whether the cookie the browser is holding is
  // still good, which is the only way to know: the app cannot read it.
  useEffect(() => {
    const controller = new AbortController()
    let active = true

    fetchCurrentUser(controller.signal)
      .then((found) => {
        if (!active) return
        setUser(found)
        setStatus('signed-in')
      })
      .catch(() => {
        if (!active) return
        setUser(null)
        setStatus('signed-out')
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [])

  /*
   * Any request can come back 401: the idle window lapses, an administrator
   * deactivates the account, someone signs out in another tab. The client raises
   * one event and this is the single place that reacts, so no screen has to.
   */
  useEffect(
    () =>
      onUnauthenticated(() => {
        setUser((current) => {
          // Only call it an expiry if there was a session to lose. A failed
          // sign-in attempt is a 401 too, and it is not an expiry.
          if (current) setReason('expired')
          return null
        })
        setStatus((current) => (current === 'checking' ? current : 'signed-out'))
      }),
    [],
  )

  const signIn = useCallback(async (email: string, password: string) => {
    const found = await postSession(email, password)
    setUser(found)
    setStatus('signed-in')
    setReason('never-signed-in')
    return found
  }, [])

  const signOut = useCallback(async () => {
    try {
      await deleteSession()
    } catch (error) {
      // A session already gone on the server is a session ended, which is what
      // was asked for. Anything else still ends it locally: leaving someone
      // apparently signed in on a shared clinic workstation is the worse failure.
      if (!(error instanceof ApiError)) throw error
    } finally {
      setUser(null)
      setStatus('signed-out')
      setReason('signed-out')
    }
  }, [])

  const value = useMemo(
    () => ({ user, status, reason, signIn, signOut }),
    [user, status, reason, signIn, signOut],
  )

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>
}

export function useAuth(): AuthContextValue {
  const value = useContext(AuthContext)
  if (!value) throw new Error('useAuth must be used inside an AuthProvider')
  return value
}
