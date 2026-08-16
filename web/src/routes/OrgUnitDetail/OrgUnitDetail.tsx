// ABOUTME: One org unit: where it sits, what sits under it, and everywhere it has sat before.
// ABOUTME: Move and retire each send the ETag they read, so a unit changed underneath is refused.

import { useCallback, useEffect, useState } from 'react'
import { Link, useNavigate, useParams } from 'react-router-dom'
import {
  ArchiveIcon,
  ArrowClockwiseIcon,
  ArrowLeftIcon,
  ArrowsOutCardinalIcon,
  BuildingsIcon,
  CaretRightIcon,
  PencilSimpleIcon,
  PlusIcon,
  ProhibitIcon,
  TreeStructureIcon,
} from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useOrgUnitTypes } from '../../app/OrgUnitTypesProvider'
import { useStatuses } from '../../app/StatusesProvider'
import { ApiError } from '../../lib/api'
import { clinicsPath, findStatus, listClinics } from '../../lib/clinics'
import {
  ancestorsOf,
  childTypesOf,
  childrenOf,
  descendantsOf,
  findType,
  getOrgUnit,
  listOrgUnits,
  listPlacements,
  moveOrgUnit,
  orgUnitsPath,
  retireOrgUnit,
  typeLabel,
} from '../../lib/orgUnits'
import { can } from '../../lib/types'
import type { Clinic, OrgUnit, Placement } from '../../lib/types'
import { formatCapacity, formatDate, formatTimestamp, shortLocation } from '../../lib/format'
import { MoveDialog } from '../../org/MoveDialog'
import { OrgTree } from '../../org/OrgTree'
import { PlacementHistory } from '../../org/PlacementHistory'
import { RetiredMark } from '../../org/RetiredMark'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { ConfirmDialog } from '../../components/ConfirmDialog/ConfirmDialog'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { StatusPill } from '../../components/StatusPill/StatusPill'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './OrgUnitDetail.css'

/*
 * The documented maximum page size. One request covers any real subtree, so the
 * count below the heading is a count rather than an estimate; if a subtree ever
 * outgrows it the `next` link says so and the sentence says "more available"
 * instead of quietly under-reporting.
 */
const CLINICS_PER_REQUEST = 200

interface Failure {
  title: string
  detail: string
  /** A 412: offer a reload, because the fix is to read the current version. */
  stale: boolean
}

export function OrgUnitDetail() {
  const { id = '' } = useParams()
  const navigate = useNavigate()
  const { user } = useAuth()
  const { types } = useOrgUnitTypes()
  const { statuses } = useStatuses()

  const [unit, setUnit] = useState<OrgUnit | null>(null)
  const [etag, setEtag] = useState('')
  /*
   * The whole collection, retired units included. The breadcrumb resolves ids
   * out of `path` against it, and a retired unit's own ancestors have to be in
   * there or its trail would break the moment it is retired.
   */
  const [units, setUnits] = useState<OrgUnit[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)

  const [clinics, setClinics] = useState<Clinic[]>([])
  const [clinicsMore, setClinicsMore] = useState(false)
  const [clinicsError, setClinicsError] = useState<Error | null>(null)

  const [placements, setPlacements] = useState<Placement[]>([])
  const [placementsError, setPlacementsError] = useState<Error | null>(null)
  const [includeSuperseded, setIncludeSuperseded] = useState(false)

  const [moving, setMoving] = useState(false)
  const [movePending, setMovePending] = useState(false)
  const [moveFailure, setMoveFailure] = useState<Failure | null>(null)

  const [retiring, setRetiring] = useState(false)
  const [retirePending, setRetirePending] = useState(false)
  const [retireFailure, setRetireFailure] = useState<Failure | null>(null)

  const allowed = can(user, 'can_read_org_units')

  useEffect(() => {
    if (!allowed) {
      setLoading(false)
      return
    }

    const controller = new AbortController()
    let active = true

    setLoading(true)
    setError(null)

    Promise.all([
      getOrgUnit(id, controller.signal),
      listOrgUnits(orgUnitsPath({ includeRetired: true }), controller.signal),
    ])
      .then(([found, collection]) => {
        if (!active) return
        setUnit(found.data)
        setEtag(found.etag)
        setUnits(collection)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setUnit(null)
        setError(caught instanceof Error ? caught : new Error('The unit could not be loaded.'))
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [allowed, id, attempt])

  useEffect(() => {
    if (!allowed) return

    const controller = new AbortController()
    let active = true

    setPlacementsError(null)

    listPlacements(id, { includeSuperseded }, controller.signal)
      .then((found) => {
        if (!active) return
        setPlacements(found)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setPlacements([])
        setPlacementsError(
          caught instanceof Error ? caught : new Error('The history could not be loaded.'),
        )
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [allowed, id, includeSuperseded, attempt])

  /*
   * The clinics anywhere below this unit, from the same subtree filter the
   * clinic list uses. Its own request, so a clinic list that fails costs the
   * panel and not the unit: the structure above is what this screen is for.
   */
  useEffect(() => {
    if (!can(user, 'can_read_clinics')) return

    const controller = new AbortController()
    let active = true

    setClinicsError(null)

    listClinics(clinicsPath({ orgUnit: id, limit: CLINICS_PER_REQUEST }), controller.signal)
      .then((page) => {
        if (!active) return
        setClinics(page.data)
        setClinicsMore(Boolean(page.next))
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setClinics([])
        setClinicsMore(false)
        setClinicsError(
          caught instanceof Error ? caught : new Error('The clinics could not be loaded.'),
        )
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [user, id, attempt])

  useEffect(() => {
    document.title = unit ? `${unit.name} - Crescendo` : 'Organization unit - Crescendo'
  }, [unit])

  const reload = useCallback(() => setAttempt((current) => current + 1), [])

  async function handleMove(parentId: string, effectiveFrom: string) {
    if (!unit) return
    setMovePending(true)
    setMoveFailure(null)
    try {
      await moveOrgUnit(
        unit.id,
        effectiveFrom ? { parent_id: parentId, effective_from: effectiveFrom } : { parent_id: parentId },
        etag,
      )
      setMoving(false)
      setMovePending(false)
      reload()
    } catch (caught) {
      setMoveFailure(describeFailure(caught, 'moved'))
      setMovePending(false)
    }
  }

  async function handleRetire() {
    if (!unit) return
    setRetirePending(true)
    setRetireFailure(null)
    try {
      await retireOrgUnit(unit.id, etag)
      navigate('/organization', { replace: true })
    } catch (caught) {
      setRetireFailure(describeFailure(caught, 'retired'))
      setRetirePending(false)
    }
  }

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

  if (loading) {
    return (
      <SkeletonRegion label="Loading this unit">
        <div className="unit-skeleton">
          <Skeleton width="22rem" height="1em" />
          <Skeleton width="16rem" height="1.75rem" />
          <Skeleton width="100%" height="12rem" radius="container" />
          <Skeleton width="100%" height="14rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  if (error || !unit) {
    const missing = error instanceof ApiError && error.status === 404
    return (
      <div className="unit">
        <BackLink />
        <Callout
          tone="danger"
          title={missing ? 'That unit is not here' : 'The unit could not be loaded'}
          live
          action={
            missing ? (
              <LinkButton to="/organization">Back to the organization</LinkButton>
            ) : (
              <Button icon={<ArrowClockwiseIcon size={14} weight="bold" />} onClick={reload}>
                Try again
              </Button>
            )
          }
        >
          {missing
            ? 'It may have been merged into another unit, or the link may be wrong. The organization screen has the current structure.'
            : 'Crescendo could not read this unit. Try again, and tell an administrator if it keeps happening.'}
        </Callout>
      </div>
    )
  }

  const type = findType(types, unit.unit_type)
  const above = ancestorsOf(unit, units)
  const children = childrenOf(unit, units)
  const descendants = descendantsOf(unit, units)
  const liveChildren = children.filter((child) => child.retired_at === null)
  const canManage = can(user, 'can_manage_org_units')
  const retired = unit.retired_at !== null
  const acceptsUnits = childTypesOf(types, unit).length > 0

  return (
    <div className="unit">
      <BackLink />

      <nav aria-label="Where this unit sits" className="unit-trail">
        <ol className="unit-trail-list">
          {above.map((ancestor) => (
            <li key={ancestor.id} className="unit-trail-step">
              <Link to={`/organization/${ancestor.id}`} className="unit-trail-link">
                {ancestor.name}
              </Link>
              <CaretRightIcon size={12} weight="bold" aria-hidden="true" className="unit-trail-caret" />
            </li>
          ))}
          <li className="unit-trail-step">
            <span aria-current="page" className="unit-trail-here">
              {unit.name}
            </span>
          </li>
        </ol>
      </nav>

      <div className="unit-header">
        <div className="unit-heading">
          <h1 className="unit-title">{unit.name}</h1>
          <div className="unit-marks">
            <span className="unit-level">{typeLabel(types, unit.unit_type)}</span>
            {unit.code ? <span className="unit-code data">{unit.code}</span> : null}
            {retired ? <RetiredMark size="medium" /> : null}
          </div>
          {type?.description ? <p className="unit-level-note">{type.description}</p> : null}
        </div>

        {canManage && !retired ? (
          <div className="unit-actions">
            {acceptsUnits ? (
              <LinkButton
                to={`/organization/new?parent=${unit.id}`}
                variant="primary"
                icon={<PlusIcon size={16} weight="bold" />}
              >
                Add inside this
              </LinkButton>
            ) : null}

            <LinkButton
              to={`/organization/${unit.id}/rename`}
              icon={<PencilSimpleIcon size={16} weight="bold" />}
            >
              Rename
            </LinkButton>

            {unit.parent_id ? (
              <MoveDialog
                subject={{ kind: 'unit', unit }}
                units={units}
                types={types}
                open={moving}
                onOpenChange={(open) => {
                  setMoving(open)
                  if (!open) setMoveFailure(null)
                }}
                trigger={
                  <Button icon={<ArrowsOutCardinalIcon size={16} weight="bold" />}>Move</Button>
                }
                pending={movePending}
                error={
                  moveFailure ? (
                    <FailureCallout failure={moveFailure} onReload={reload} />
                  ) : null
                }
                onConfirm={handleMove}
              />
            ) : null}

            <ConfirmDialog
              open={retiring}
              onOpenChange={(open) => {
                setRetiring(open)
                if (!open) setRetireFailure(null)
              }}
              trigger={
                <Button variant="secondary" icon={<ArchiveIcon size={16} weight="bold" />}>
                  Retire
                </Button>
              }
              title={`Retire ${unit.name}?`}
              description={describeRetire(unit, liveChildren.length, typeLabel(types, unit.unit_type))}
              confirmLabel="Retire it"
              pendingLabel="Retiring"
              pending={retirePending}
              confirmDisabled={liveChildren.length > 0}
              onConfirm={handleRetire}
              error={
                retireFailure ? <FailureCallout failure={retireFailure} onReload={reload} /> : null
              }
            />
          </div>
        ) : null}
      </div>

      {retired ? (
        <Callout tone="info" title="This unit is retired">
          It no longer appears in the organization unless retired units are asked for, and nothing
          new can be added inside it. Its record and its history are kept exactly as they were.
        </Callout>
      ) : null}

      <section className="unit-panel" aria-labelledby="unit-contents">
        <h2 className="unit-panel-title" id="unit-contents">
          Inside this unit
        </h2>
        <div className="unit-panel-body">
          {descendants.length === 0 ? (
            <EmptyState
              icon={TreeStructureIcon}
              title="Nothing sits inside this yet"
              description={
                acceptsUnits
                  ? canManage && !retired
                    ? 'Add the first unit inside it and it will appear here for everyone on your team.'
                    : 'Units added inside it by your administrators will appear here.'
                  : // No article in front of a label that comes from reference
                    // data: "A Area" is what that produces sooner or later.
                    `${typeLabel(types, unit.unit_type)} is the last level, so no other units sit inside one.`
              }
              action={
                acceptsUnits && canManage && !retired ? (
                  <LinkButton to={`/organization/new?parent=${unit.id}`} variant="primary">
                    Add inside this
                  </LinkButton>
                ) : null
              }
            />
          ) : (
            <OrgTree
              units={descendants}
              all={units}
              types={types}
              caption={`Everything inside ${unit.name}, one row per unit, each in the column for its own level.`}
            />
          )}
        </div>
      </section>

      {can(user, 'can_read_clinics') ? (
        <section className="unit-panel" aria-labelledby="unit-clinics">
          <h2 className="unit-panel-title" id="unit-clinics">
            Clinics
          </h2>
          <div className="unit-panel-body">
            {clinicsError ? (
              <div className="unit-panel-body-padded">
                <Callout
                  tone="warning"
                  title="The clinics could not be loaded"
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
                  Everything else on this screen is current; only the clinics here are missing.
                </Callout>
              </div>
            ) : clinics.length === 0 ? (
              <EmptyState
                icon={BuildingsIcon}
                title="No clinics here yet"
                description={`No clinic sits anywhere inside ${unit.name}. One placed there from its own screen will appear here.`}
              />
            ) : (
              <>
                <p className="unit-clinics-count">
                  {describeClinicCount(clinics.length, clinicsMore, unit.name)}{' '}
                  <Link to={`/clinics?org_unit=${unit.id}`} className="unit-clinics-link">
                    See them in the clinic list
                  </Link>
                </p>
                <table className="unit-clinics-table">
                  <caption className="visually-hidden">
                    {`Clinics in ${unit.name} and everything under it, one row each.`}
                  </caption>
                  <thead>
                    <tr>
                      <th scope="col" className="unit-clinics-th">
                        Clinic
                      </th>
                      <th scope="col" className="unit-clinics-th">
                        Status
                      </th>
                      <th scope="col" className="unit-clinics-th">
                        Location
                      </th>
                      <th scope="col" className="unit-clinics-th unit-clinics-th-numeric">
                        Capacity
                      </th>
                    </tr>
                  </thead>
                  <tbody>
                    {clinics.map((clinic) => (
                      <tr key={clinic.id}>
                        <th scope="row" className="unit-clinics-cell unit-clinics-cell-name">
                          <Link to={`/clinics/${clinic.id}`} className="unit-clinics-link">
                            {clinic.name}
                          </Link>
                        </th>
                        <td className="unit-clinics-cell">
                          <StatusPill
                            status={findStatus(statuses, clinic.status)}
                            fallbackCode={clinic.status}
                          />
                        </td>
                        <td className="unit-clinics-cell">{shortLocation(clinic)}</td>
                        <td className="unit-clinics-cell unit-clinics-cell-numeric data">
                          {formatCapacity(clinic.capacity)}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </>
            )}
          </div>
        </section>
      ) : null}

      <section className="unit-panel" aria-labelledby="unit-history">
        <h2 className="unit-panel-title" id="unit-history">
          Placement history
        </h2>
        <div className="unit-panel-body unit-panel-body-padded">
          {placementsError ? (
            <Callout
              tone="warning"
              title="The history could not be loaded"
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
              Everything else on this screen is current; only the history below is missing.
            </Callout>
          ) : (
            <PlacementHistory
              placements={placements}
              units={units}
              subjectKind="org_unit"
              includeSuperseded={includeSuperseded}
              onIncludeSupersededChange={setIncludeSuperseded}
            />
          )}
        </div>
      </section>

      <p className="unit-meta">
        Added {formatTimestamp(unit.created_at)}. Last changed {formatTimestamp(unit.updated_at)},
        revision <span className="data">{unit.version}</span>
        {retired ? `. Retired ${formatDate(unit.retired_at?.split('T')[0] ?? null)}` : ''}.{' '}
        <span className="data unit-id">{unit.id}</span>
      </p>
    </div>
  )
}

function BackLink() {
  return (
    <Link to="/organization" className="unit-back">
      <ArrowLeftIcon size={14} weight="bold" aria-hidden="true" />
      <span>The whole organization</span>
    </Link>
  )
}

function FailureCallout({ failure, onReload }: { failure: Failure; onReload: () => void }) {
  return (
    <Callout
      tone="danger"
      title={failure.title}
      live
      action={
        failure.stale ? (
          <Button
            size="small"
            icon={<ArrowClockwiseIcon size={14} weight="bold" />}
            onClick={onReload}
          >
            Reload this unit
          </Button>
        ) : null
      }
    >
      {failure.detail}
    </Callout>
  )
}

/*
 * Retirement is not deletion and the words have to say so. The unit stays, its
 * placements stay, and everything that pointed at it still resolves; what
 * changes is that it stops being part of the current structure.
 */
/**
 * How many clinics sit below this unit. The count is of what was actually read,
 * so a truncated page says so rather than reporting the page size as a total.
 */
function describeClinicCount(count: number, hasMore: boolean, name: string): string {
  const noun = count === 1 ? 'clinic' : 'clinics'
  return hasMore
    ? `${count} ${noun} loaded in ${name} and everything under it, more available.`
    : `${count} ${noun} in ${name} and everything under it.`
}

function describeRetire(unit: OrgUnit, liveChildren: number, level: string): string {
  if (liveChildren > 0) {
    return `${liveChildren} ${liveChildren === 1 ? 'unit still sits' : 'units still sit'} inside ${unit.name}, so it cannot be retired yet. Move them somewhere else or retire them first, then come back.`
  }
  return `${unit.name} stops being part of the current organization. Nothing is deleted: the ${level.toLowerCase()} record and its full placement history are kept, and it reappears here whenever retired units are asked for.`
}

function describeFailure(error: unknown, verb: 'moved' | 'retired'): Failure {
  if (error instanceof ApiError) {
    if (error.isStale) {
      return {
        title: 'Someone changed this unit first',
        detail: `It was changed by someone else while this page was open, so it was not ${verb}. Reload it, check the change still makes sense, and try again.`,
        stale: true,
      }
    }
    if (error.status === 404) {
      return {
        title: 'This unit is no longer here',
        detail: 'It has been removed, probably by someone else. Go back to the organization screen for the current structure.',
        stale: false,
      }
    }
    if (error.status === 403) {
      return {
        title: 'Your account cannot change the organization',
        detail: 'Ask an administrator to make the change, or to change what your account can do.',
        stale: false,
      }
    }
    if (error.status === 422) {
      /*
       * Whichever field the server pointed at. There is no form here to attach
       * a message to, and the pointer is not knowable in advance: a move can be
       * refused for the destination or for the date it would take effect, and
       * matching only on /parent_id leaves the reader with "1 field failed
       * validation", which explains nothing.
       */
      const [first] = Object.values(error.fieldErrors())
      return {
        title: `It was not ${verb}`,
        detail: first ?? error.problem.detail ?? error.problem.title,
        stale: false,
      }
    }
    if (error.status >= 500) {
      return {
        title: `It was not ${verb}`,
        detail: 'The server could not complete the change. The failure has been logged; try again in a moment.',
        stale: false,
      }
    }
    return { title: `It was not ${verb}`, detail: error.problem.detail ?? error.problem.title, stale: false }
  }
  return {
    title: `It was not ${verb}`,
    detail: 'Crescendo could not be reached. Check your connection and try again.',
    stale: false,
  }
}
