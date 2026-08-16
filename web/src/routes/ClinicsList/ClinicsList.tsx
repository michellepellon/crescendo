// ABOUTME: The clinics table: status filter, keyset pagination and column sorting.
// ABOUTME: Sorting is over the rows already loaded, and the table says so rather than implying more.

import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { Link, useSearchParams } from 'react-router-dom'
import {
  ArrowClockwiseIcon,
  ArrowDownIcon,
  ArrowUpIcon,
  BuildingsIcon,
  FunnelSimpleIcon,
  PlusIcon,
} from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useOrgUnitTypes } from '../../app/OrgUnitTypesProvider'
import { useStatuses } from '../../app/StatusesProvider'
import { ApiError } from '../../lib/api'
import { activeStatuses, clinicsPath, findStatus, listClinics } from '../../lib/clinics'
import { ancestorsOf, findUnit, listOrgUnits, orgUnitsPath, typeLabel } from '../../lib/orgUnits'
import { can } from '../../lib/types'
import type { Clinic, ClinicStatus, OrgUnit, OrgUnitType } from '../../lib/types'
import { formatCapacity, formatPhone, shortLocation } from '../../lib/format'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { SelectField } from '../../components/Field/SelectField'
import { StatusPill } from '../../components/StatusPill/StatusPill'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './ClinicsList.css'

type SortKey = 'name' | 'status' | 'location' | 'capacity'
type SortDirection = 'ascending' | 'descending'

const ALL_STATUSES = 'all'
const EVERYWHERE = 'everywhere'

const COLUMNS: { key: SortKey; label: string; numeric?: boolean }[] = [
  { key: 'name', label: 'Clinic' },
  { key: 'status', label: 'Status' },
  { key: 'location', label: 'Location' },
  { key: 'capacity', label: 'Capacity', numeric: true },
]

export function ClinicsList() {
  const { user } = useAuth()
  const { statuses, loading: statusesLoading, error: statusesError, reload } = useStatuses()
  const { types } = useOrgUnitTypes()
  const [searchParams, setSearchParams] = useSearchParams()

  /*
   * Both filters live in the query string rather than in state, so a filtered
   * list is a link somebody can send and the back button undoes a filter
   * instead of leaving the screen.
   */
  const statusFilter = searchParams.get('status') ?? ALL_STATUSES
  const unitFilter = searchParams.get('org_unit') ?? EVERYWHERE

  const [units, setUnits] = useState<OrgUnit[]>([])
  const [clinics, setClinics] = useState<Clinic[]>([])
  const [nextUrl, setNextUrl] = useState<string | undefined>(undefined)
  const [loading, setLoading] = useState(true)
  const [loadingMore, setLoadingMore] = useState(false)
  const [error, setError] = useState<ApiError | Error | null>(null)
  const [sort, setSort] = useState<{ key: SortKey; direction: SortDirection }>({
    key: 'name',
    direction: 'ascending',
  })
  const [attempt, setAttempt] = useState(0)

  const loadMoreRef = useRef<HTMLButtonElement>(null)

  useEffect(() => {
    document.title = 'Clinics - Crescendo'
  }, [])

  /*
   * The tree, for naming the filter's choices and the unit in the sentence
   * above the table. Its own request: a clinic list that cannot say which area
   * a filter refers to is still a working clinic list, so a failure here costs
   * the filter and nothing else. Retired units come too, so a link to one still
   * resolves to a name.
   */
  useEffect(() => {
    const controller = new AbortController()
    let active = true

    listOrgUnits(orgUnitsPath({ includeRetired: true }), controller.signal)
      .then((found) => {
        if (!active) return
        setUnits(found)
      })
      .catch(() => {
        if (!active || controller.signal.aborted) return
        setUnits([])
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [])

  // The first page. Refetched whenever a filter changes or a retry is asked for.
  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setLoading(true)
    setError(null)

    const path = clinicsPath({
      ...(statusFilter === ALL_STATUSES ? {} : { status: statusFilter }),
      ...(unitFilter === EVERYWHERE ? {} : { orgUnit: unitFilter }),
    })

    listClinics(path, controller.signal)
      .then((page) => {
        if (!active) return
        setClinics(page.data)
        setNextUrl(page.next)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setClinics([])
        setNextUrl(undefined)
        setError(caught instanceof Error ? caught : new Error('The clinics could not be loaded.'))
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [statusFilter, unitFilter, attempt])

  const loadMore = useCallback(async () => {
    if (!nextUrl || loadingMore) return
    setLoadingMore(true)
    setError(null)
    try {
      const page = await listClinics(nextUrl)
      setClinics((current) => [...current, ...page.data])
      setNextUrl(page.next)
    } catch (caught) {
      setError(caught instanceof Error ? caught : new Error('The next page could not be loaded.'))
    } finally {
      setLoadingMore(false)
      // Focus does not move on its own, so a keyboard user stays exactly where
      // they were and the new rows are simply there.
      loadMoreRef.current?.focus()
    }
  }, [nextUrl, loadingMore])

  const visible = activeStatuses(statuses)

  const sorted = useMemo(
    () => sortClinics(clinics, statuses, sort.key, sort.direction),
    [clinics, statuses, sort],
  )

  function toggleSort(key: SortKey) {
    setSort((current) =>
      current.key === key
        ? { key, direction: current.direction === 'ascending' ? 'descending' : 'ascending' }
        : { key, direction: 'ascending' },
    )
  }

  function changeFilter(key: 'status' | 'org_unit', value: string, unset: string) {
    const next = new URLSearchParams(searchParams)
    if (value === unset) next.delete(key)
    else next.set(key, value)
    setSearchParams(next, { replace: true })
  }

  function clearFilters() {
    const next = new URLSearchParams(searchParams)
    next.delete('status')
    next.delete('org_unit')
    setSearchParams(next, { replace: true })
  }

  const filterLabel =
    statusFilter === ALL_STATUSES
      ? null
      : (findStatus(statuses, statusFilter)?.label ?? statusFilter)

  const filterUnit = unitFilter === EVERYWHERE ? undefined : findUnit(units, unitFilter)
  const filtered = statusFilter !== ALL_STATUSES || unitFilter !== EVERYWHERE

  /*
   * Every current unit, plus whichever one the URL asks about even if it has
   * been retired -- a link to a retired area still has to be readable, and a
   * picker that silently drops the value it is showing is worse than one row of
   * history.
   */
  const unitOptions = units.filter(
    (unit) => unit.retired_at === null || unit.id === unitFilter,
  )

  const canCreate = can(user, 'can_write_clinics')

  return (
    <div className="clinics">
      <div className="clinics-header">
        <div>
          <h1 className="clinics-title">Clinics</h1>
          <p className="clinics-subtitle">
            {loading
              ? 'Loading the clinic list.'
              : describeCount(
                  sorted.length,
                  Boolean(nextUrl),
                  filterLabel,
                  filterUnit?.name ?? null,
                )}
          </p>
        </div>

        {canCreate ? (
          <LinkButton to="/clinics/new" variant="primary" icon={<PlusIcon size={16} weight="bold" />}>
            New clinic
          </LinkButton>
        ) : null}
      </div>

      <div className="clinics-toolbar">
        <div className="clinics-filter">
          <SelectField
            label="Filter by status"
            value={statusFilter}
            onValueChange={(value) => changeFilter('status', value, ALL_STATUSES)}
            disabled={statusesLoading || Boolean(statusesError)}
            options={[
              { value: ALL_STATUSES, label: 'All statuses' },
              ...visible.map((status) => ({ value: status.code, label: status.label })),
            ]}
          />
        </div>

        {/* Offered only once the tree is in hand. An empty picker asks for a
            choice that cannot be made, which is worse than not asking. */}
        {unitOptions.length > 0 ? (
          <div className="clinics-filter">
            <SelectField
              label="Filter by part of the organization"
              helper="Includes everything below the unit you choose."
              value={unitFilter}
              onValueChange={(value) => changeFilter('org_unit', value, EVERYWHERE)}
              options={[
                { value: EVERYWHERE, label: 'Everywhere' },
                ...unitOptions.map((unit) => ({
                  value: unit.id,
                  label: unit.name,
                  description: describePlace(unit, units, types),
                })),
              ]}
            />
          </div>
        ) : null}

        {filtered ? (
          <Button
            variant="ghost"
            size="small"
            icon={<FunnelSimpleIcon size={14} weight="bold" />}
            onClick={clearFilters}
          >
            Clear filters
          </Button>
        ) : null}
      </div>

      {statusesError ? (
        <div className="clinics-notice">
          <Callout
            tone="warning"
            title="Status names are unavailable"
            action={
              <Button
                size="small"
                icon={<ArrowClockwiseIcon size={14} weight="bold" />}
                onClick={reload}
              >
                Try again
              </Button>
            }
          >
            The clinics below are listed with their raw status codes until the status list loads.
          </Callout>
        </div>
      ) : null}

      {error ? (
        <div className="clinics-notice">
          <Callout
            tone="danger"
            title="The clinic list could not be loaded"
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
        </div>
      ) : null}

      <div className="clinics-panel">
        {loading ? (
          <ClinicsSkeleton />
        ) : sorted.length === 0 && !error ? (
          <EmptyState
            icon={BuildingsIcon}
            title={describeEmpty(filterLabel, filterUnit?.name ?? null)}
            description={
              filtered
                ? 'Clear the filters to see the rest of the clinics.'
                : canCreate
                  ? 'Add the first clinic and it will appear here for everyone on your team.'
                  : 'Clinics added by your administrators will appear here.'
            }
            action={
              filtered ? (
                <Button onClick={clearFilters}>Show all clinics</Button>
              ) : canCreate ? (
                <LinkButton to="/clinics/new" variant="primary">
                  New clinic
                </LinkButton>
              ) : null
            }
          />
        ) : (
          <ClinicsTable
            clinics={sorted}
            statuses={statuses}
            sort={sort}
            onSort={toggleSort}
            filtered={filtered}
          />
        )}
      </div>

      {nextUrl && !loading ? (
        <div className="clinics-more">
          <Button ref={loadMoreRef} pending={loadingMore} pendingLabel="Loading" onClick={loadMore}>
            Load more clinics
          </Button>
          <p className="clinics-more-note">
            Showing the first {sorted.length}. Sorting applies to the rows loaded so far.
          </p>
        </div>
      ) : null}
    </div>
  )
}

function ClinicsTable({
  clinics,
  statuses,
  sort,
  onSort,
  filtered,
}: {
  clinics: Clinic[]
  statuses: ClinicStatus[]
  sort: { key: SortKey; direction: SortDirection }
  onSort: (key: SortKey) => void
  filtered: boolean
}) {
  return (
    <table className="clinics-table">
      <caption className="visually-hidden">
        Clinics{filtered ? ', filtered' : ''}. Use the column buttons to sort the rows that are
        loaded.
      </caption>
      <thead>
        <tr>
          {COLUMNS.map((column) => {
            const active = sort.key === column.key
            const Arrow = sort.direction === 'ascending' ? ArrowUpIcon : ArrowDownIcon
            return (
              <th
                key={column.key}
                scope="col"
                aria-sort={active ? sort.direction : 'none'}
                className={column.numeric ? 'clinics-th clinics-th-numeric' : 'clinics-th'}
              >
                <button
                  type="button"
                  className="clinics-sort"
                  onClick={() => onSort(column.key)}
                >
                  <span>{column.label}</span>
                  {active ? (
                    <Arrow size={12} weight="bold" aria-hidden="true" />
                  ) : (
                    <span className="clinics-sort-space" aria-hidden="true" />
                  )}
                </button>
              </th>
            )
          })}
          <th scope="col" className="clinics-th">
            Phone
          </th>
        </tr>
      </thead>
      <tbody>
        {clinics.map((clinic) => (
          <tr key={clinic.id}>
            <th scope="row" className="clinics-cell clinics-cell-name">
              <Link to={`/clinics/${clinic.id}`} className="clinics-link">
                {clinic.name}
              </Link>
              {clinic.cost_center ? (
                <span className="clinics-cost-center data">{clinic.cost_center}</span>
              ) : null}
            </th>
            <td className="clinics-cell">
              <StatusPill status={findStatus(statuses, clinic.status)} fallbackCode={clinic.status} />
            </td>
            <td className="clinics-cell">{shortLocation(clinic)}</td>
            <td className="clinics-cell clinics-cell-numeric data">
              {formatCapacity(clinic.capacity)}
            </td>
            <td className="clinics-cell">
              <a className="clinics-link data" href={`tel:${clinic.phone}`}>
                {formatPhone(clinic.phone)}
              </a>
            </td>
          </tr>
        ))}
      </tbody>
    </table>
  )
}

function ClinicsSkeleton() {
  return (
    <SkeletonRegion label="Loading clinics">
      <div className="clinics-skeleton">
        {Array.from({ length: 8 }, (_, index) => (
          <div key={index} className="clinics-skeleton-row">
            <Skeleton width="60%" height="1.1em" />
            <Skeleton width="5.5rem" height="1.25rem" radius="pill" />
            <Skeleton width="70%" height="1.1em" />
            <Skeleton width="3rem" height="1.1em" />
            <Skeleton width="8rem" height="1.1em" />
          </div>
        ))}
      </div>
    </SkeletonRegion>
  )
}

function describeCount(
  count: number,
  hasMore: boolean,
  filterLabel: string | null,
  placeName: string | null,
): string {
  const noun = count === 1 ? 'clinic' : 'clinics'
  const status = filterLabel ? ` with the status ${filterLabel}` : ''
  const place = placeName ? ` in ${placeName}` : ''
  return hasMore
    ? `${count} ${noun} loaded${status}${place}, more available.`
    : `${count} ${noun}${status}${place}.`
}

/** The empty state's heading, naming whichever filters produced the emptiness. */
function describeEmpty(filterLabel: string | null, placeName: string | null): string {
  if (filterLabel && placeName) return `No clinics are ${filterLabel.toLowerCase()} in ${placeName}`
  if (placeName) return `No clinics in ${placeName}`
  if (filterLabel) return `No clinics are ${filterLabel.toLowerCase()}`
  return 'No clinics yet'
}

/** "Area, inside Crescendo" -- enough to tell a level from the one above it. */
function describePlace(unit: OrgUnit, units: OrgUnit[], types: OrgUnitType[]): string {
  const above = ancestorsOf(unit, units)
  const label = typeLabel(types, unit.unit_type)
  const retired = unit.retired_at === null ? '' : ', retired'
  return above.length === 0
    ? `${label}${retired}`
    : `${label}, inside ${above.map((one) => one.name).join(' / ')}${retired}`
}

function describeLoadError(error: Error): string {
  if (error instanceof ApiError) {
    if (error.status === 429) {
      return (
        error.problem.detail ?? 'Crescendo is limiting requests right now. Wait a moment and retry.'
      )
    }
    if (error.status === 403) {
      return 'Your account does not have access to the clinic list. Ask an administrator if that is wrong.'
    }
    if (error.status >= 500) {
      return 'The server could not answer. The failure has been logged; try again in a moment.'
    }
    return error.problem.detail ?? error.problem.title
  }
  return 'Crescendo could not be reached. Check your connection and try again.'
}

function sortClinics(
  clinics: Clinic[],
  statuses: ClinicStatus[],
  key: SortKey,
  direction: SortDirection,
): Clinic[] {
  const factor = direction === 'ascending' ? 1 : -1
  return [...clinics].sort((left, right) => factor * compare(left, right, statuses, key))
}

function compare(left: Clinic, right: Clinic, statuses: ClinicStatus[], key: SortKey): number {
  switch (key) {
    case 'capacity':
      return left.capacity - right.capacity
    case 'status': {
      // Reference order, so the sort matches the order an administrator chose
      // rather than the alphabet.
      const leftOrder = findStatus(statuses, left.status)?.display_order ?? Number.MAX_SAFE_INTEGER
      const rightOrder = findStatus(statuses, right.status)?.display_order ?? Number.MAX_SAFE_INTEGER
      return leftOrder - rightOrder || left.name.localeCompare(right.name)
    }
    case 'location':
      return shortLocation(left).localeCompare(shortLocation(right)) ||
        left.name.localeCompare(right.name)
    case 'name':
    default:
      return left.name.localeCompare(right.name)
  }
}
