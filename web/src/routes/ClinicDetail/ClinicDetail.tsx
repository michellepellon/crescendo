// ABOUTME: The full clinic record, with edit and delete offered only to accounts that have them.
// ABOUTME: Delete sends the ETag it read, so a record changed underneath is refused, not overwritten.

import { useCallback, useEffect, useState } from 'react'
import type { ReactNode } from 'react'
import { Link, useNavigate, useParams } from 'react-router-dom'
import {
  ArrowClockwiseIcon,
  ArrowLeftIcon,
  PencilSimpleIcon,
  TrashIcon,
} from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useStatuses } from '../../app/StatusesProvider'
import { ApiError } from '../../lib/api'
import { deleteClinic, findStatus, getClinic } from '../../lib/clinics'
import { can } from '../../lib/types'
import type { Clinic } from '../../lib/types'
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
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { ConfirmDialog } from '../../components/ConfirmDialog/ConfirmDialog'
import { StatusPill } from '../../components/StatusPill/StatusPill'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './ClinicDetail.css'

export function ClinicDetail() {
  const { id = '' } = useParams()
  const navigate = useNavigate()
  const { user } = useAuth()
  const { statuses } = useStatuses()

  const [clinic, setClinic] = useState<Clinic | null>(null)
  const [etag, setEtag] = useState('')
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)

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

  useEffect(() => {
    document.title = clinic ? `${clinic.name} - Crescendo` : 'Clinic - Crescendo'
  }, [clinic])

  const reload = useCallback(() => setAttempt((current) => current + 1), [])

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

  return (
    <div className="detail">
      <BackLink />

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

        {canEdit || canDelete ? (
          <div className="detail-actions">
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
