// ABOUTME: The organization hierarchy screen: the whole tree at once, with retired units optional.
// ABOUTME: The collection is not paginated, so this is the entire structure, not the first page of it.

import { useEffect, useState } from 'react'
import { useSearchParams } from 'react-router-dom'
import { ArrowClockwiseIcon, PlusIcon, ProhibitIcon, TreeStructureIcon } from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useOrgUnitTypes } from '../../app/OrgUnitTypesProvider'
import { ApiError } from '../../lib/api'
import { listOrgUnits, orgUnitsPath } from '../../lib/orgUnits'
import { can } from '../../lib/types'
import type { OrgUnit } from '../../lib/types'
import { OrgTree } from '../../org/OrgTree'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './Organization.css'

const RETIRED_PARAM = 'retired'

export function Organization() {
  const { user } = useAuth()
  const { types, loading: typesLoading, error: typesError, reload: reloadTypes } = useOrgUnitTypes()
  const [searchParams, setSearchParams] = useSearchParams()

  const includeRetired = searchParams.get(RETIRED_PARAM) === 'true'

  const [units, setUnits] = useState<OrgUnit[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)

  const allowed = can(user, 'can_read_org_units')

  useEffect(() => {
    document.title = 'Organization - Crescendo'
  }, [])

  useEffect(() => {
    if (!allowed) {
      setLoading(false)
      return
    }

    const controller = new AbortController()
    let active = true

    setLoading(true)
    setError(null)

    listOrgUnits(orgUnitsPath({ includeRetired }), controller.signal)
      .then((found) => {
        if (!active) return
        setUnits(found)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setUnits([])
        setError(
          caught instanceof Error ? caught : new Error('The organization could not be loaded.'),
        )
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [allowed, includeRetired, attempt])

  if (!allowed) {
    return (
      <EmptyState
        icon={ProhibitIcon}
        title="Your account cannot see the organization"
        description="Viewing areas and markets needs a role with organization access. Ask an administrator if you think that is wrong."
        action={<LinkButton to="/clinics">Back to clinics</LinkButton>}
      />
    )
  }

  function toggleRetired(next: boolean) {
    const params = new URLSearchParams(searchParams)
    if (next) params.set(RETIRED_PARAM, 'true')
    else params.delete(RETIRED_PARAM)
    setSearchParams(params, { replace: true })
  }

  const canManage = can(user, 'can_manage_org_units')
  const retiredCount = units.filter((unit) => unit.retired_at !== null).length

  return (
    <div className="organization">
      <div className="organization-header">
        <div>
          <h1 className="organization-title">Organization</h1>
          <p className="organization-subtitle">
            {loading || typesLoading ? 'Loading the organization.' : describe(units.length, retiredCount)}
          </p>
        </div>

        {canManage ? (
          <LinkButton
            to="/organization/new"
            variant="primary"
            icon={<PlusIcon size={16} weight="bold" />}
          >
            New unit
          </LinkButton>
        ) : null}
      </div>

      <div className="organization-toolbar">
        <label className="organization-toggle">
          <input
            type="checkbox"
            checked={includeRetired}
            onChange={(event) => toggleRetired(event.target.checked)}
          />
          <span>Include retired units</span>
        </label>
      </div>

      {typesError ? (
        <Callout
          tone="warning"
          title="The level names are unavailable"
          action={
            <Button
              size="small"
              icon={<ArrowClockwiseIcon size={14} weight="bold" />}
              onClick={reloadTypes}
            >
              Try again
            </Button>
          }
        >
          The columns below are headed with the raw level codes until the reference data loads.
        </Callout>
      ) : null}

      {error ? (
        <Callout
          tone="danger"
          title="The organization could not be loaded"
          live
          action={
            <Button
              size="small"
              icon={<ArrowClockwiseIcon size={14} weight="bold" />}
              onClick={() => setAttempt((current) => current + 1)}
            >
              Try again
            </Button>
          }
        >
          {describeLoadError(error)}
        </Callout>
      ) : null}

      <div className="organization-panel">
        {loading ? (
          <OrganizationSkeleton />
        ) : units.length === 0 && !error ? (
          <EmptyState
            icon={TreeStructureIcon}
            title="No units yet"
            description={
              canManage
                ? 'Add the top-level unit first, then the levels beneath it. Everything you add appears here for everyone on your team.'
                : 'Areas and markets added by your administrators will appear here.'
            }
            action={
              canManage ? (
                <LinkButton to="/organization/new" variant="primary">
                  New unit
                </LinkButton>
              ) : null
            }
          />
        ) : (
          <OrgTree
            units={units}
            all={units}
            types={types}
            caption="The organization, one row per unit. Each unit sits in the column for its own level, and the rows run in tree order so a unit always follows the one it belongs to."
          />
        )}
      </div>
    </div>
  )
}

function OrganizationSkeleton() {
  return (
    <SkeletonRegion label="Loading the organization">
      <div className="organization-skeleton">
        {Array.from({ length: 7 }, (_, index) => (
          <div key={index} className="organization-skeleton-row">
            <Skeleton width={index % 3 === 0 ? '70%' : '0'} height="1.1em" />
            <Skeleton width={index % 3 === 1 ? '70%' : '0'} height="1.1em" />
            <Skeleton width={index % 3 === 2 ? '70%' : '0'} height="1.1em" />
            <Skeleton width="4rem" height="1.1em" />
            <Skeleton width="5rem" height="1.1em" />
          </div>
        ))}
      </div>
    </SkeletonRegion>
  )
}

function describe(total: number, retired: number): string {
  const noun = total === 1 ? 'unit' : 'units'
  if (retired === 0) return `${total} ${noun}.`
  return `${total} ${noun}, ${retired} of them retired.`
}

function describeLoadError(error: Error): string {
  if (error instanceof ApiError) {
    if (error.status === 403) {
      return 'Your account does not have access to the organization. Ask an administrator if that is wrong.'
    }
    if (error.status === 429) {
      return error.problem.detail ?? 'Crescendo is limiting requests right now. Wait a moment and retry.'
    }
    if (error.status >= 500) {
      return 'The server could not answer. The failure has been logged; try again in a moment.'
    }
    return error.problem.detail ?? error.problem.title
  }
  return 'Crescendo could not be reached. Check your connection and try again.'
}
