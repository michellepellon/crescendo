// ABOUTME: Loads the clinic status reference data once and shares it with every screen.
// ABOUTME: Codes and labels are configuration, so no screen may hardcode them.

import { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react'
import type { ReactNode } from 'react'
import { listClinicStatuses } from '../lib/clinics'
import type { ClinicStatus } from '../lib/types'

interface StatusesContextValue {
  statuses: ClinicStatus[]
  loading: boolean
  error: string | null
  reload: () => void
}

const StatusesContext = createContext<StatusesContextValue | null>(null)

export function StatusesProvider({ children }: { children: ReactNode }) {
  const [statuses, setStatuses] = useState<ClinicStatus[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)
  const [attempt, setAttempt] = useState(0)

  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setLoading(true)
    setError(null)

    listClinicStatuses(controller.signal)
      .then((found) => {
        if (!active) return
        setStatuses(found)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setStatuses([])
        setLoading(false)
        setError(
          caught instanceof Error && caught.message
            ? caught.message
            : 'The clinic statuses could not be loaded.',
        )
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [attempt])

  const reload = useCallback(() => setAttempt((current) => current + 1), [])

  const value = useMemo(
    () => ({ statuses, loading, error, reload }),
    [statuses, loading, error, reload],
  )

  return <StatusesContext.Provider value={value}>{children}</StatusesContext.Provider>
}

export function useStatuses(): StatusesContextValue {
  const value = useContext(StatusesContext)
  if (!value) throw new Error('useStatuses must be used inside a StatusesProvider')
  return value
}
