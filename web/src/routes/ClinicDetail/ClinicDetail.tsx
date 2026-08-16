// ABOUTME: The full clinic record, where it sits in the organization, and the actions each role has.
// ABOUTME: Delete and move both send the ETag they read, so a record changed underneath is refused.

import { useCallback, useEffect, useState } from 'react'
import type { ReactNode } from 'react'
import { Link, useNavigate, useParams } from 'react-router-dom'
import {
  ArrowClockwiseIcon,
  ArrowLeftIcon,
  ArrowsOutCardinalIcon,
  CaretRightIcon,
  PencilSimpleIcon,
  TrashIcon,
} from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useOrgUnitTypes } from '../../app/OrgUnitTypesProvider'
import { useStatuses } from '../../app/StatusesProvider'
import { ApiError } from '../../lib/api'
import {
  deleteClinic,
  findStatus,
  getClinic,
  listClinicPlacements,
  moveClinic,
} from '../../lib/clinics'
import { ancestorsOf, findUnit, listOrgUnits, orgUnitsPath } from '../../lib/orgUnits'
import { can } from '../../lib/types'
import type { Clinic, OrgUnit, Placement } from '../../lib/types'
import {
  addressLines,
  dayLabel,
  formatCapacity,
  formatDate,
  formatPhone,
  formatTime,
  formatTimestamp,
  timeZoneLabel,
} from '../../lib/format'
import { MoveDialog } from '../../org/MoveDialog'
import { PlacementHistory } from '../../org/PlacementHistory'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { ConfirmDialog } from '../../components/ConfirmDialog/ConfirmDialog'
import { StatusPill } from '../../components/StatusPill/StatusPill'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './ClinicDetail.css'

/** A refused write: a banner, or messages against the controls, never both. */
interface MoveFailure {
  banner: { title: string; detail: string; stale: boolean } | null
  fields: { destination?: string | undefined; effectiveFrom?: string | undefined }
}

export function ClinicDetail() {
  const { id = '' } = useParams()
  const navigate = useNavigate()
  const { user } = useAuth()
  const { statuses } = useStatuses()
  const { types } = useOrgUnitTypes()

  const [clinic, setClinic] = useState<Clinic | null>(null)
  const [etag, setEtag] = useState('')
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)

  /*
   * The whole tree, retired units included. The trail resolves `path` ids
   * against it, and a clinic in a market that has since been retired still has
   * to say where it is rather than showing a gap.
   */
  const [units, setUnits] = useState<OrgUnit[]>([])
  const [unitsFailed, setUnitsFailed] = useState(false)

  const [placements, setPlacements] = useState<Placement[]>([])
  const [placementsFailed, setPlacementsFailed] = useState(false)
  const [includeSuperseded, setIncludeSuperseded] = useState(false)

  const [moving, setMoving] = useState(false)
  const [movePending, setMovePending] = useState(false)
  const [moveFailure, setMoveFailure] = useState<MoveFailure | null>(null)

  const [confirming, setConfirming] = useState(false)
  const [deleting, setDeleting] = useState(false)
  const [deleteError, setDeleteError] = useState<{ title: string; detail: string } | null>(null)

  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setLoading(true)
    setError(null)

    getClinic(id, controller.signal)
      .then((result) => {
        if (!active) return
        setClinic(result.data)
        setEtag(result.etag)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setClinic(null)
        setError(caught instanceof Error ? caught : new Error('The clinic could not be loaded.'))
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [id, attempt])

  /*
   * The tree is its own request rather than part of the one above, because a
   * clinic record that loaded is worth showing even if the organization did
   * not. Everything the tree feeds -- the trail, the destinations, the names in
   * the history -- degrades on its own.
   */
  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setUnitsFailed(false)

    listOrgUnits(orgUnitsPath({ includeRetired: true }), controller.signal)
      .then((found) => {
        if (!active) return
        setUnits(found)
      })
      .catch(() => {
        if (!active || controller.signal.aborted) return
        setUnits([])
        setUnitsFailed(true)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [attempt])

  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setPlacementsFailed(false)

    listClinicPlacements(id, { includeSuperseded }, controller.signal)
      .then((found) => {
        if (!active) return
        setPlacements(found)
      })
      .catch(() => {
        if (!active || controller.signal.aborted) return
        setPlacements([])
        setPlacementsFailed(true)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [id, includeSuperseded, attempt])

  useEffect(() => {
    document.title = clinic ? `${clinic.name} - Crescendo` : 'Clinic - Crescendo'
  }, [clinic])

  const reload = useCallback(() => setAttempt((current) => current + 1), [])

  async function handleMove(orgUnitId: string, effectiveFrom: string) {
    setMovePending(true)
    setMoveFailure(null)
    try {
      await moveClinic(
        id,
        effectiveFrom
          ? { org_unit_id: orgUnitId, effective_from: effectiveFrom }
          : { org_unit_id: orgUnitId },
        etag,
      )
      setMoving(false)
      setMovePending(false)
      // The move bumps the version, so the tag held here is now stale for any
      // later write. Re-reading is not a refresh, it is what keeps edits legal.
      reload()
    } catch (caught) {
      setMoveFailure(describeMoveFailure(caught))
      setMovePending(false)
    }
  }

  async function handleDelete() {
    setDeleting(true)
    setDeleteError(null)
    try {
      await deleteClinic(id, etag)
      navigate('/clinics', { replace: true })
    } catch (caught) {
      setDeleteError(describeDeleteFailure(caught))
      setDeleting(false)
    }
  }

  if (loading) {
    return (
      <SkeletonRegion label="Loading this clinic">
        <div className="detail-skeleton">
          <Skeleton width="18rem" height="1.75rem" />
          <Skeleton width="100%" height="10rem" radius="container" />
          <Skeleton width="100%" height="14rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  if (error || !clinic) {
    return (
      <div className="detail">
        <BackLink />
        <Callout
          tone="danger"
          title={notFound(error) ? 'That clinic is not here' : 'The clinic could not be loaded'}
          live
          action={
            notFound(error) ? (
              <LinkButton to="/clinics">Back to clinics</LinkButton>
            ) : (
              <Button icon={<ArrowClockwiseIcon size={14} weight="bold" />} onClick={reload}>
                Try again
              </Button>
            )
          }
        >
          {notFound(error)
            ? 'It may have been deleted, or the link may be wrong. The clinic list will have the current records.'
            : 'Crescendo could not read this record. Try again, and tell an administrator if it keeps happening.'}
        </Callout>
      </div>
    )
  }

  const status = findStatus(statuses, clinic.status)
  const canEdit = can(user, 'can_write_clinics')
  const canDelete = can(user, 'can_delete_clinics')
  const canMove = can(user, 'can_move_clinics')

  const home = findUnit(units, clinic.org_unit_id)
  // The trail is the home plus everything above it, outermost first. Every step
  // is a link: an ancestor is somewhere to go, and so is the home itself, which
  // is where this clinic's neighbours are.
  const trail = home ? [...ancestorsOf(home, units), home] : []

  return (
    <div className="detail">
      <BackLink />

      {trail.length > 0 ? (
        <nav aria-label="Where this clinic sits" className="detail-trail">
          <ol className="detail-trail-list">
            {trail.map((unit) => (
              <li key={unit.id} className="detail-trail-step">
                <Link to={`/organization/${unit.id}`} className="detail-trail-link">
                  {unit.name}
                </Link>
                <CaretRightIcon
                  size={12}
                  weight="bold"
                  aria-hidden="true"
                  className="detail-trail-caret"
                />
              </li>
            ))}
          </ol>
        </nav>
      ) : clinic.org_unit_id !== null ? (
        /* Placed, but the tree that names its home did not load. Saying nothing
           would read as unplaced, which is a different fact about the record. */
        <p className="detail-unplaced">
          <span className="detail-unplaced-title">Where this clinic sits is unavailable.</span>{' '}
          {unitsFailed
            ? 'The organization could not be read just now, so the trail is missing. Everything else on this screen is current.'
            : 'It is placed under a unit that is not in the organization, which an administrator should look at.'}
        </p>
      ) : (
        /* Unplaced is a real state, not a failure: a clinic is created without a
           home and given one deliberately. So it is stated, not alarmed about,
           and the words say what it costs rather than that something is wrong. */
        <p className="detail-unplaced">
          <span className="detail-unplaced-title">Not in the organization yet.</span> It sits under
          no unit, so it is left out of every list filtered by one.
        </p>
      )}

      <div className="detail-header">
        <div className="detail-heading">
          <h1 className="detail-title">{clinic.name}</h1>
          <div className="detail-status">
            <StatusPill status={status} fallbackCode={clinic.status} />
            {status?.description ? (
              <span className="detail-status-note">{status.description}</span>
            ) : null}
          </div>
        </div>

        {canEdit || canDelete || canMove ? (
          <div className="detail-actions">
            {canMove ? (
              <MoveDialog
                subject={{ kind: 'clinic', clinic }}
                units={units}
                types={types}
                open={moving}
                onOpenChange={(open) => {
                  setMoving(open)
                  if (!open) setMoveFailure(null)
                }}
                trigger={
                  <Button icon={<ArrowsOutCardinalIcon size={16} weight="bold" />}>
                    {clinic.org_unit_id === null ? 'Place' : 'Move'}
                  </Button>
                }
                pending={movePending}
                fieldErrors={moveFailure?.fields}
                error={
                  moveFailure?.banner ? (
                    <Callout
                      tone="danger"
                      title={moveFailure.banner.title}
                      live
                      action={
                        moveFailure.banner.stale ? (
                          <Button
                            size="small"
                            icon={<ArrowClockwiseIcon size={14} weight="bold" />}
                            onClick={() => {
                              setMoving(false)
                              setMoveFailure(null)
                              reload()
                            }}
                          >
                            Reload this clinic
                          </Button>
                        ) : null
                      }
                    >
                      {moveFailure.banner.detail}
                    </Callout>
                  ) : null
                }
                onConfirm={handleMove}
              />
            ) : null}
            {canEdit ? (
              <LinkButton
                to={`/clinics/${clinic.id}/edit`}
                variant="primary"
                icon={<PencilSimpleIcon size={16} weight="bold" />}
              >
                Edit clinic
              </LinkButton>
            ) : null}
            {canDelete ? (
              <ConfirmDialog
                open={confirming}
                onOpenChange={(open) => {
                  setConfirming(open)
                  if (!open) setDeleteError(null)
                }}
                trigger={
                  <Button variant="secondary" icon={<TrashIcon size={16} weight="bold" />}>
                    Delete
                  </Button>
                }
                title={`Delete ${clinic.name}?`}
                description="The clinic record is removed for everyone. This cannot be undone from Crescendo."
                confirmLabel="Delete clinic"
                pendingLabel="Deleting"
                pending={deleting}
                onConfirm={handleDelete}
                error={
                  deleteError ? (
                    <Callout
                      tone="danger"
                      title={deleteError.title}
                      live
                      action={
                        <Button
                          size="small"
                          icon={<ArrowClockwiseIcon size={14} weight="bold" />}
                          onClick={() => {
                            setConfirming(false)
                            setDeleteError(null)
                            reload()
                          }}
                        >
                          Reload this clinic
                        </Button>
                      }
                    >
                      {deleteError.detail}
                    </Callout>
                  ) : null
                }
              />
            ) : null}
          </div>
        ) : null}
      </div>

      <div className="detail-grid">
        <Panel title="Operations">
          <Row label="Capacity">
            <span className="data">{formatCapacity(clinic.capacity)}</span> clients
          </Row>
          <Row label="Time zone">{timeZoneLabel(clinic.time_zone)}</Row>
          <Row label="Opened">{clinic.opened_on ? formatDate(clinic.opened_on) : 'Not recorded'}</Row>
          <Row label="Closed">{clinic.closed_on ? formatDate(clinic.closed_on) : 'Not closed'}</Row>
        </Panel>

        <Panel title="Contact">
          <Row label="Phone">
            <a className="detail-link data" href={`tel:${clinic.phone}`}>
              {formatPhone(clinic.phone)}
            </a>
          </Row>
          <Row label="Fax">
            {clinic.fax ? <span className="data">{formatPhone(clinic.fax)}</span> : 'Not recorded'}
          </Row>
          <Row label="Email">
            {clinic.email ? (
              <a className="detail-link" href={`mailto:${clinic.email}`}>
                {clinic.email}
              </a>
            ) : (
              'Not recorded'
            )}
          </Row>
        </Panel>

        <Panel title="Address" body="plain">
          <address className="detail-address">
            {addressLines(clinic).map((line) => (
              <span key={line}>{line}</span>
            ))}
          </address>
          {clinic.latitude !== null && clinic.longitude !== null ? (
            <p className="detail-coords data">
              {clinic.latitude}, {clinic.longitude}
            </p>
          ) : null}
        </Panel>

        <Panel title="Identifiers">
          <Row label="NPI">
            {clinic.npi ? <span className="data">{clinic.npi}</span> : 'Not recorded'}
          </Row>
          <Row label="Cost center">
            {clinic.cost_center ? (
              <span className="data">{clinic.cost_center}</span>
            ) : (
              'Not recorded'
            )}
          </Row>
          <Row label="Record ID">
            <span className="data detail-id">{clinic.id}</span>
          </Row>
        </Panel>

        <Panel title="Opening hours" wide body="plain">
          {clinic.hours.length === 0 ? (
            <p className="detail-empty">
              No hours recorded. {canEdit ? 'Add them from the edit screen.' : ''}
            </p>
          ) : (
            <table className="detail-hours">
              <caption className="visually-hidden">Opening hours, by day</caption>
              <tbody>
                {clinic.hours.map((entry) => (
                  <tr key={entry.day}>
                    <th scope="row">{dayLabel(entry.day)}</th>
                    <td className="data">
                      {formatTime(entry.opens)} to {formatTime(entry.closes)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </Panel>

        <Panel title="Placement history" wide body="plain">
          {placementsFailed ? (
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
              Everything else on this screen is current; only the history here is missing.
            </Callout>
          ) : (
            <PlacementHistory
              placements={placements}
              units={units}
              subjectKind="clinic"
              includeSuperseded={includeSuperseded}
              onIncludeSupersededChange={setIncludeSuperseded}
            />
          )}
        </Panel>
      </div>

      <p className="detail-meta">
        Added {formatTimestamp(clinic.created_at)}. Last changed{' '}
        {formatTimestamp(clinic.updated_at)}, revision <span className="data">{clinic.version}</span>
        .
      </p>

    </div>
  )
}

function BackLink() {
  return (
    <Link to="/clinics" className="detail-back">
      <ArrowLeftIcon size={14} weight="bold" aria-hidden="true" />
      <span>All clinics</span>
    </Link>
  )
}

function Panel({
  title,
  wide = false,
  body = 'list',
  children,
}: {
  title: string
  wide?: boolean
  /** A panel of label/value rows is a description list; anything else is not. */
  body?: 'list' | 'plain'
  children: ReactNode
}) {
  const Body = body === 'list' ? 'dl' : 'div'
  return (
    <section className={wide ? 'detail-panel detail-panel-wide' : 'detail-panel'}>
      <h2 className="detail-panel-title">{title}</h2>
      <Body className="detail-panel-body">{children}</Body>
    </section>
  )
}

function Row({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="detail-row">
      <dt className="detail-row-label">{label}</dt>
      <dd className="detail-row-value">{children}</dd>
    </div>
  )
}

function notFound(error: Error | null): boolean {
  return error instanceof ApiError && error.status === 404
}

/*
 * A refused move, sorted into the place the reader can act on.
 *
 * A 422 is about a value in the dialog, so it belongs on the control that holds
 * that value. Which control is not knowable in advance and cannot be assumed
 * from the pointer either: verified against the running API, a destination at
 * the wrong level comes back pointed at /parent_id, and an unknown unit comes
 * back with no errors array at all. So /effective_from claims the date field and
 * everything else lands on the destination, which is the only other thing that
 * was sent. Anything that is not a 422 is about the request rather than a field,
 * and gets the banner.
 */
function describeMoveFailure(error: unknown): MoveFailure {
  if (error instanceof ApiError) {
    if (error.status === 422) {
      const fields = error.fieldErrors()
      const effectiveFrom = fields['effective_from']
      const destination = Object.entries(fields).find(([key]) => key !== 'effective_from')?.[1]
      if (effectiveFrom || destination) return { banner: null, fields: { destination, effectiveFrom } }
      return {
        banner: null,
        fields: { destination: error.problem.detail ?? error.problem.title },
      }
    }
    if (error.isStale) {
      return {
        banner: {
          title: 'Someone changed this clinic first',
          detail:
            'It was changed by someone else while this page was open, so it was not moved. Reload it, check the move still makes sense, and try again.',
          stale: true,
        },
        fields: {},
      }
    }
    if (error.status === 404) {
      return {
        banner: {
          title: 'It was not moved',
          detail:
            'This clinic is no longer here, probably deleted by someone else. Go back to the list for the current records.',
          stale: false,
        },
        fields: {},
      }
    }
    if (error.status === 403) {
      return {
        banner: {
          title: 'Your account cannot move clinics',
          detail: 'Ask an administrator to move it, or to change what your account can do.',
          stale: false,
        },
        fields: {},
      }
    }
    if (error.status >= 500) {
      return {
        banner: {
          title: 'It was not moved',
          detail:
            'The server could not complete the change. The failure has been logged; try again in a moment.',
          stale: false,
        },
        fields: {},
      }
    }
    return {
      banner: {
        title: 'It was not moved',
        detail: error.problem.detail ?? error.problem.title,
        stale: false,
      },
      fields: {},
    }
  }
  return {
    banner: {
      title: 'It was not moved',
      detail: 'Crescendo could not be reached. Check your connection and try again.',
      stale: false,
    },
    fields: {},
  }
}

function describeDeleteFailure(error: unknown): { title: string; detail: string } {
  if (error instanceof ApiError) {
    if (error.status === 412 || error.status === 428) {
      return {
        title: 'Someone changed this clinic first',
        detail:
          'It was edited by someone else while this page was open, so it was not deleted. Reload it, check whether it still needs to go, and try again.',
      }
    }
    if (error.status === 404) {
      return {
        title: 'It is already gone',
        detail: 'This clinic has been deleted, probably by someone else. Go back to the list.',
      }
    }
    if (error.status === 403) {
      return {
        title: 'Your account cannot delete clinics',
        detail: 'Ask an administrator to delete it, or to change what your account can do.',
      }
    }
    return { title: 'It was not deleted', detail: error.problem.detail ?? error.problem.title }
  }
  return {
    title: 'It was not deleted',
    detail: 'Crescendo could not be reached. Check your connection and try again.',
  }
}
