// ABOUTME: Loads the org unit type reference data once and shares it with the organization screens.
// ABOUTME: The ladder of levels is configuration, so no screen may name a level itself.

import { createContext, useCallback, useContext, useEffect, useMemo, useState } from 'react'
import type { ReactNode } from 'react'
import { listOrgUnitTypes } from '../lib/orgUnits'
import type { OrgUnitType } from '../lib/types'

interface OrgUnitTypesContextValue {
  types: OrgUnitType[]
  loading: boolean
  error: string | null
  reload: () => void
}

const OrgUnitTypesContext = createContext<OrgUnitTypesContextValue | null>(null)

/*
 * Mounted around the organization routes rather than at the top of the app.
 * The types are only needed here, and a provider that loads on every screen
 * would spend a request on the clinics table that never reads the answer. It
 * stays mounted while navigating between the organization screens, so the fetch
 * happens once per visit to the section, not once per page.
 */
export function OrgUnitTypesProvider({ children }: { children: ReactNode }) {
  const [types, setTypes] = useState<OrgUnitType[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)
  const [attempt, setAttempt] = useState(0)

  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setLoading(true)
    setError(null)

    listOrgUnitTypes(controller.signal)
      .then((found) => {
        if (!active) return
        setTypes(found)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setTypes([])
        setLoading(false)
        setError(
          caught instanceof Error && caught.message
            ? caught.message
            : 'The organization levels could not be loaded.',
        )
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [attempt])

  const reload = useCallback(() => setAttempt((current) => current + 1), [])

  const value = useMemo(
    () => ({ types, loading, error, reload }),
    [types, loading, error, reload],
  )

  return <OrgUnitTypesContext.Provider value={value}>{children}</OrgUnitTypesContext.Provider>
}

export function useOrgUnitTypes(): OrgUnitTypesContextValue {
  const value = useContext(OrgUnitTypesContext)
  if (!value) throw new Error('useOrgUnitTypes must be used inside an OrgUnitTypesProvider')
  return value
}
