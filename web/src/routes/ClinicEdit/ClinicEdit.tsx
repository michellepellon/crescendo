// ABOUTME: The edit screen. Sends only the changed members, with the ETag it read.
// ABOUTME: When someone else got there first the conflict is explained, with both ways out.

import { useCallback, useEffect, useRef, useState } from 'react'
import { Link, useNavigate, useParams } from 'react-router-dom'
import { ArrowClockwiseIcon, ArrowLeftIcon, ProhibitIcon } from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useStatuses } from '../../app/StatusesProvider'
import { ApiError } from '../../lib/api'
import { getClinic, updateClinic } from '../../lib/clinics'
import { can } from '../../lib/types'
import type { Clinic } from '../../lib/types'
import {
  ClinicForm,
  changedMembers,
  clinicToFormValues,
  forgetDraft,
  toClinicWrite,
} from '../../clinics/ClinicForm'
import type { ClinicFormValues } from '../../clinics/ClinicForm'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './ClinicEdit.css'

type Banner =
  | { kind: 'message'; title: string; detail: string }
  /* A 412: the record moved under us. Both ways forward are offered by name. */
  | { kind: 'conflict' }
  | { kind: 'nothing-changed' }

export function ClinicEdit() {
  const { id = '' } = useParams()
  const navigate = useNavigate()
  const { user } = useAuth()
  const { statuses, loading: statusesLoading } = useStatuses()

  const [clinic, setClinic] = useState<Clinic | null>(null)
  const [etag, setEtag] = useState('')
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)
  /* Bumped to rebuild the form from a freshly loaded record. */
  const [formGeneration, setFormGeneration] = useState(0)

  const [submitting, setSubmitting] = useState(false)
  const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({})
  const [banner, setBanner] = useState<Banner | null>(null)

  const draftKey = `clinic-edit:${id}`
  // The last values submitted, so the conflict resolution can send them again
  // against a fresh ETag without asking anyone to retype.
  const lastAttemptRef = useRef<ClinicFormValues | null>(null)

  useEffect(() => {
    const controller = new AbortController()
    let active = true

    setLoading(true)
    setLoadError(null)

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
        setLoadError(
          caught instanceof Error ? caught : new Error('The clinic could not be loaded.'),
        )
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [id, attempt])

  useEffect(() => {
    document.title = clinic ? `Edit ${clinic.name} - Crescendo` : 'Edit clinic - Crescendo'
  }, [clinic])

  const save = useCallback(
    async (values: ClinicFormValues, current: Clinic, currentEtag: string) => {
      const changes = changedMembers(toClinicWrite(clinicToFormValues(current)), toClinicWrite(values))

      if (Object.keys(changes).length === 0) {
        setBanner({ kind: 'nothing-changed' })
        setSubmitting(false)
        return
      }

      try {
        await updateClinic(current.id, changes, currentEtag)
        forgetDraft(draftKey)
        navigate(`/clinics/${current.id}`, { replace: true })
      } catch (error) {
        if (error instanceof ApiError) {
          const perField = error.fieldErrors()
          setFieldErrors(perField)
          /*
           * One announcement, not two. When the server named the fields, the
           * form's own summary says what is wrong and where; adding a banner as
           * well means a screen reader reads two live regions over each other.
           */
          if (error.isStale) setBanner({ kind: 'conflict' })
          else if (Object.keys(perField).length > 0) setBanner(null)
          else setBanner(describeSaveFailure(error))
        } else {
          setBanner({
            kind: 'message',
            title: 'Your changes were not saved',
            detail:
              'Crescendo could not be reached. Everything you typed is still here; check your connection and try again.',
          })
        }
        setSubmitting(false)
      }
    },
    [draftKey, navigate],
  )

  function handleSubmit(values: ClinicFormValues) {
    if (!clinic) return
    lastAttemptRef.current = values
    setSubmitting(true)
    setFieldErrors({})
    setBanner(null)
    void save(values, clinic, etag)
  }

  /** Re-reads the record, then sends the same edits against the version just read. */
  async function applyOverTheirs() {
    const values = lastAttemptRef.current
    if (!values || !clinic) return

    setSubmitting(true)
    setBanner(null)

    try {
      const fresh = await getClinic(clinic.id)
      setClinic(fresh.data)
      setEtag(fresh.etag)
      await save(values, fresh.data, fresh.etag)
    } catch (error) {
      setBanner(
        error instanceof ApiError
          ? describeSaveFailure(error)
          : {
              kind: 'message',
              title: 'Your changes were not saved',
              detail: 'Crescendo could not be reached. Check your connection and try again.',
            },
      )
      setSubmitting(false)
    }
  }

  /** Throws away the unsaved edits and shows the record as it now stands. */
  async function discardAndReload() {
    if (!clinic) return
    setSubmitting(true)
    setBanner(null)
    try {
      const fresh = await getClinic(clinic.id)
      forgetDraft(draftKey)
      setClinic(fresh.data)
      setEtag(fresh.etag)
      setFieldErrors({})
      setFormGeneration((generation) => generation + 1)
      lastAttemptRef.current = null
    } catch {
      setBanner({
        kind: 'message',
        title: 'The current version could not be loaded',
        detail: 'Your edits are still on screen. Try again in a moment.',
      })
    } finally {
      setSubmitting(false)
    }
  }

  if (!can(user, 'can_write_clinics')) {
    return (
      <EmptyState
        icon={ProhibitIcon}
        title="Your account cannot edit clinics"
        description="Editing needs a role with write access. Ask an administrator if you think that is wrong."
        action={<LinkButton to={`/clinics/${id}`}>Back to the clinic</LinkButton>}
      />
    )
  }

  if (loading || statusesLoading) {
    return (
      <SkeletonRegion label="Loading this clinic for editing">
        <div className="clinic-edit-skeleton">
          <Skeleton width="16rem" height="1.75rem" />
          <Skeleton width="100%" height="20rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  if (loadError || !clinic) {
    const missing = loadError instanceof ApiError && loadError.status === 404
    return (
      <div className="clinic-edit">
        <Callout
          tone="danger"
          title={missing ? 'That clinic is not here' : 'The clinic could not be loaded'}
          live
          action={
            missing ? (
              <LinkButton to="/clinics">Back to clinics</LinkButton>
            ) : (
              <Button
                icon={<ArrowClockwiseIcon size={14} weight="bold" />}
                onClick={() => setAttempt((count) => count + 1)}
              >
                Try again
              </Button>
            )
          }
        >
          {missing
            ? 'It may have been deleted while this link was open.'
            : 'Crescendo could not read this record. Try again in a moment.'}
        </Callout>
      </div>
    )
  }

  return (
    <div className="clinic-edit">
      <Link to={`/clinics/${clinic.id}`} className="clinic-edit-back">
        <ArrowLeftIcon size={14} weight="bold" aria-hidden="true" />
        <span>Back to {clinic.name}</span>
      </Link>

      <header className="clinic-edit-header">
        <h1 className="clinic-edit-title">Edit {clinic.name}</h1>
        <p className="clinic-edit-subtitle">
          Only what you change is sent, so a colleague editing a different field at the same time
          does not lose their work.
        </p>
      </header>

      <ClinicForm
        key={`${clinic.id}:${formGeneration}`}
        statuses={statuses}
        initial={clinicToFormValues(clinic)}
        draftKey={draftKey}
        submitLabel="Save changes"
        pendingLabel="Saving"
        submitting={submitting}
        fieldErrors={fieldErrors}
        cancelTo={`/clinics/${clinic.id}`}
        onSubmit={handleSubmit}
        banner={renderBanner(banner, clinic, {
          onApply: applyOverTheirs,
          onDiscard: discardAndReload,
          pending: submitting,
        })}
      />
    </div>
  )
}

function renderBanner(
  banner: Banner | null,
  clinic: Clinic,
  handlers: { onApply: () => void; onDiscard: () => void; pending: boolean },
) {
  if (!banner) return null

  if (banner.kind === 'nothing-changed') {
    return (
      <Callout tone="info" title="Nothing has changed yet" live>
        This record already matches what is on screen, so there was nothing to save. Change
        something, or leave the form to go back.
      </Callout>
    )
  }

  if (banner.kind === 'conflict') {
    return (
      <Callout
        tone="warning"
        title="Someone else saved this clinic while you were editing"
        live
        action={
          <>
            <Button
              variant="primary"
              size="small"
              pending={handlers.pending}
              pendingLabel="Saving"
              onClick={handlers.onApply}
            >
              Apply my changes to their version
            </Button>
            <Button size="small" disabled={handlers.pending} onClick={handlers.onDiscard}>
              Discard mine and reload
            </Button>
          </>
        }
      >
        Your edits have not been saved. Crescendo was holding revision {clinic.version} and the
        clinic has moved on since. Applying your changes keeps their edits to every field you did
        not touch; reloading throws yours away and shows the current record.
      </Callout>
    )
  }

  return (
    <Callout tone="danger" title={banner.title} live>
      {banner.detail}
    </Callout>
  )
}

function describeSaveFailure(error: ApiError): Banner {
  if (error.status === 403) {
    return {
      kind: 'message',
      title: 'Your account cannot edit clinics',
      detail: 'Nothing was saved. Ask an administrator to change what your account can do.',
    }
  }
  if (error.status === 404) {
    return {
      kind: 'message',
      title: 'This clinic has been deleted',
      detail: 'Someone removed it while you were editing, so there is nothing left to save.',
    }
  }
  if (error.status === 429) {
    return {
      kind: 'message',
      title: 'Too many requests just now',
      detail: error.problem.detail ?? 'Wait a moment and press Save changes again.',
    }
  }
  if (error.status >= 500) {
    return {
      kind: 'message',
      title: 'Crescendo could not save your changes',
      detail: 'The failure has been logged. Your entries are still here; try again shortly.',
    }
  }
  if (error.status === 422) {
    return {
      kind: 'message',
      title: 'Your changes were not saved',
      detail: 'Correct the fields marked below and press Save changes again.',
    }
  }
  return {
    kind: 'message',
    title: 'Your changes were not saved',
    detail: error.problem.detail ?? error.problem.title,
  }
}
