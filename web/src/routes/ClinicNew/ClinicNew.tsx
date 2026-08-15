// ABOUTME: The new-clinic screen. One idempotency key per attempt that the server never saw.
// ABOUTME: A retry after a timeout returns the clinic already created rather than making a second.

import { useEffect, useRef, useState } from 'react'
import { useNavigate } from 'react-router-dom'
import { ProhibitIcon } from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useStatuses } from '../../app/StatusesProvider'
import { ApiError } from '../../lib/api'
import { createClinic, newIdempotencyKey } from '../../lib/clinics'
import { can } from '../../lib/types'
import {
  ClinicForm,
  EMPTY_CLINIC_FORM,
  forgetDraft,
  toClinicWrite,
} from '../../clinics/ClinicForm'
import type { ClinicFormValues } from '../../clinics/ClinicForm'
import { Callout } from '../../components/Callout/Callout'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { LinkButton } from '../../components/Button/Button'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './ClinicNew.css'

const DRAFT_KEY = 'clinic-new'

export function ClinicNew() {
  const navigate = useNavigate()
  const { user } = useAuth()
  const { statuses, loading: statusesLoading } = useStatuses()

  const [submitting, setSubmitting] = useState(false)
  const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({})
  const [banner, setBanner] = useState<{ title: string; detail: string } | null>(null)

  /*
   * Held across attempts on purpose. If a create times out, the record may
   * already exist; sending the same key on the retry gets that record back
   * instead of a duplicate clinic. It is replaced only once the server has
   * answered with a refusal, because the next attempt will carry a different body.
   */
  const idempotencyKey = useRef(newIdempotencyKey())

  useEffect(() => {
    document.title = 'New clinic - Crescendo'
  }, [])

  if (!can(user, 'can_write_clinics')) {
    return (
      <EmptyState
        icon={ProhibitIcon}
        title="Your account cannot add clinics"
        description="Adding a clinic needs a role with write access. Ask an administrator if you think that is wrong."
        action={<LinkButton to="/clinics">Back to clinics</LinkButton>}
      />
    )
  }

  async function handleSubmit(values: ClinicFormValues) {
    setSubmitting(true)
    setFieldErrors({})
    setBanner(null)

    try {
      const created = await createClinic(toClinicWrite(values), idempotencyKey.current)
      forgetDraft(DRAFT_KEY)
      navigate(`/clinics/${created.data.id}`, { replace: true })
    } catch (error) {
      if (error instanceof ApiError) {
        // The server saw this request and turned it down, so the next attempt
        // carries a different body and needs a key of its own.
        if (error.status >= 400 && error.status < 500) {
          idempotencyKey.current = newIdempotencyKey()
        }
        const perField = error.fieldErrors()
        setFieldErrors(perField)
        // The form's own summary already names every field the server rejected.
        // A banner as well is a second live region talking over the first.
        setBanner(Object.keys(perField).length > 0 ? null : describeCreateFailure(error))
      } else {
        setBanner({
          title: 'The clinic was not saved',
          detail:
            'Crescendo could not be reached. Your entries are still here; check your connection and try again.',
        })
      }
      setSubmitting(false)
    }
  }

  if (statusesLoading) {
    return (
      <SkeletonRegion label="Loading the new clinic form">
        <div className="clinic-new-skeleton">
          <Skeleton width="16rem" height="1.75rem" />
          <Skeleton width="100%" height="20rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  return (
    <div className="clinic-new">
      <header className="clinic-new-header">
        <h1 className="clinic-new-title">New clinic</h1>
        <p className="clinic-new-subtitle">
          Everything marked required has to be filled in before this can be saved.
        </p>
      </header>

      <ClinicForm
        statuses={statuses}
        initial={EMPTY_CLINIC_FORM}
        draftKey={DRAFT_KEY}
        submitLabel="Create clinic"
        pendingLabel="Creating"
        submitting={submitting}
        fieldErrors={fieldErrors}
        cancelTo="/clinics"
        onSubmit={handleSubmit}
        banner={
          banner ? (
            <Callout tone="danger" title={banner.title} live>
              {banner.detail}
            </Callout>
          ) : null
        }
      />
    </div>
  )
}

function describeCreateFailure(error: ApiError): { title: string; detail: string } {
  if (error.status === 422 && error.problem.type.endsWith('/idempotency-key-reused')) {
    return {
      title: 'That looked like a repeat of a different clinic',
      detail: 'Nothing was saved. Press Create clinic once more and it will go through.',
    }
  }
  if (error.status === 409) {
    return {
      title: 'This clinic is still being saved',
      detail: 'An earlier attempt has not finished yet. Wait a few seconds, then try again.',
    }
  }
  if (error.status === 403) {
    return {
      title: 'Your account cannot add clinics',
      detail: 'Nothing was saved. Ask an administrator to change what your account can do.',
    }
  }
  if (error.status === 429) {
    return {
      title: 'Too many requests just now',
      detail: error.problem.detail ?? 'Wait a moment and press Create clinic again.',
    }
  }
  if (error.status >= 500) {
    return {
      title: 'Crescendo could not save this clinic',
      detail:
        'The failure has been logged. Press Create clinic again; a duplicate cannot be created by retrying.',
    }
  }
  if (error.status === 422) {
    return {
      title: 'This clinic was not saved',
      detail: 'Correct the fields marked below and try again.',
    }
  }
  return {
    title: 'This clinic was not saved',
    detail: error.problem.detail ?? error.problem.title,
  }
}
