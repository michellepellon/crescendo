// ABOUTME: Renaming a unit. Name and code only, because those are the only things a patch may change.
// ABOUTME: Sends the ETag it read, so a unit someone else renamed first is refused, not overwritten.

import { useEffect, useRef, useState } from 'react'
import { Link, useNavigate, useParams } from 'react-router-dom'
import { ArrowClockwiseIcon, ArrowLeftIcon, ProhibitIcon } from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { useOrgUnitTypes } from '../../app/OrgUnitTypesProvider'
import { ApiError } from '../../lib/api'
import { getOrgUnit, renameOrgUnit, typeLabel } from '../../lib/orgUnits'
import { can } from '../../lib/types'
import type { OrgUnit } from '../../lib/types'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { TextField } from '../../components/Field/TextField'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './OrgUnitRename.css'

/*
 * There is no parent field on this screen and that is deliberate, matching the
 * API: PATCH takes a name and a code and refuses a parent, because moving is a
 * dated fact that leaves a placement behind rather than a value that gets
 * overwritten. The link to the move action is on the unit's own screen, where
 * it gets its own confirmation.
 */

type Banner =
  | { kind: 'message'; title: string; detail: string }
  /* A 412: someone else renamed it while this screen was open. */
  | { kind: 'conflict' }
  | { kind: 'nothing-changed' }

export function OrgUnitRename() {
  const { id = '' } = useParams()
  const navigate = useNavigate()
  const { user } = useAuth()
  const { types } = useOrgUnitTypes()

  const [unit, setUnit] = useState<OrgUnit | null>(null)
  const [etag, setEtag] = useState('')
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)

  const [name, setName] = useState('')
  const [code, setCode] = useState('')
  const [submitting, setSubmitting] = useState(false)
  const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({})
  const [banner, setBanner] = useState<Banner | null>(null)

  // What was last submitted, so a conflict can be resolved by sending the same
  // change against a freshly read version rather than asking anyone to retype.
  const lastAttempt = useRef<{ name: string; code: string } | null>(null)

  const allowed = can(user, 'can_manage_org_units')

  useEffect(() => {
    if (!allowed) {
      setLoading(false)
      return
    }

    const controller = new AbortController()
    let active = true

    setLoading(true)
    setLoadError(null)

    getOrgUnit(id, controller.signal)
      .then((found) => {
        if (!active) return
        setUnit(found.data)
        setEtag(found.etag)
        setName(found.data.name)
        setCode(found.data.code ?? '')
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setUnit(null)
        setLoadError(caught instanceof Error ? caught : new Error('The unit could not be loaded.'))
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [allowed, id, attempt])

  useEffect(() => {
    document.title = unit ? `Rename ${unit.name} - Crescendo` : 'Rename unit - Crescendo'
  }, [unit])

  if (!allowed) {
    return (
      <EmptyState
        icon={ProhibitIcon}
        title="Your account cannot rename organization units"
        description="Changing the organization needs a role with manage access. Ask an administrator if you think that is wrong."
        action={<LinkButton to="/organization">Back to the organization</LinkButton>}
      />
    )
  }

  /** Only the members that actually changed travel, which is what a merge patch is for. */
  function changesFor(current: OrgUnit, values: { name: string; code: string }) {
    const changes: { name?: string; code?: string | null } = {}
    const nextName = values.name.trim()
    const nextCode = values.code.trim() === '' ? null : values.code.trim()
    if (nextName !== current.name) changes.name = nextName
    if (nextCode !== current.code) changes.code = nextCode
    return changes
  }

  async function save(current: OrgUnit, currentEtag: string, values: { name: string; code: string }) {
    const changes = changesFor(current, values)

    if (Object.keys(changes).length === 0) {
      setBanner({ kind: 'nothing-changed' })
      setSubmitting(false)
      return
    }

    try {
      await renameOrgUnit(current.id, changes, currentEtag)
      navigate(`/organization/${current.id}`, { replace: true })
    } catch (caught) {
      if (caught instanceof ApiError) {
        const perField = caught.fieldErrors()
        setFieldErrors(perField)
        // One announcement, not two: when the server named the fields, the
        // fields say so themselves and a banner as well is two live regions
        // talking over each other.
        if (caught.isStale) setBanner({ kind: 'conflict' })
        else if (Object.keys(perField).length > 0) setBanner(null)
        else setBanner(describeSaveFailure(caught))
      } else {
        setBanner({
          kind: 'message',
          title: 'The new name was not saved',
          detail:
            'Crescendo could not be reached. What you typed is still here; check your connection and try again.',
        })
      }
      setSubmitting(false)
    }
  }

  function handleSubmit(event: React.FormEvent) {
    event.preventDefault()
    if (!unit) return
    lastAttempt.current = { name, code }
    setSubmitting(true)
    setFieldErrors({})
    setBanner(null)
    void save(unit, etag, { name, code })
  }

  /** Re-reads the unit, then sends the same change against the version just read. */
  async function applyOverTheirs() {
    const values = lastAttempt.current
    if (!values) return
    setSubmitting(true)
    setBanner(null)
    try {
      const fresh = await getOrgUnit(id)
      setUnit(fresh.data)
      setEtag(fresh.etag)
      await save(fresh.data, fresh.etag, values)
    } catch (caught) {
      setBanner(
        caught instanceof ApiError
          ? describeSaveFailure(caught)
          : {
              kind: 'message',
              title: 'The new name was not saved',
              detail: 'Crescendo could not be reached. Check your connection and try again.',
            },
      )
      setSubmitting(false)
    }
  }

  if (loading) {
    return (
      <SkeletonRegion label="Loading this unit">
        <div className="unit-rename-skeleton">
          <Skeleton width="16rem" height="1.75rem" />
          <Skeleton width="100%" height="14rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  if (loadError || !unit) {
    const missing = loadError instanceof ApiError && loadError.status === 404
    return (
      <div className="unit-rename">
        <BackLink to="/organization" />
        <Callout
          tone="danger"
          title={missing ? 'That unit is not here' : 'The unit could not be loaded'}
          live
          action={
            missing ? (
              <LinkButton to="/organization">Back to the organization</LinkButton>
            ) : (
              <Button
                icon={<ArrowClockwiseIcon size={14} weight="bold" />}
                onClick={() => setAttempt((current) => current + 1)}
              >
                Try again
              </Button>
            )
          }
        >
          {missing
            ? 'It may have been removed, or the link may be wrong. The organization screen has the current structure.'
            : 'Crescendo could not read this unit, so there is nothing to rename yet.'}
        </Callout>
      </div>
    )
  }

  return (
    <div className="unit-rename">
      <BackLink to={`/organization/${unit.id}`} />

      <header className="unit-rename-header">
        <h1 className="unit-rename-title">Rename {unit.name}</h1>
        <p className="unit-rename-subtitle">
          This changes what the {typeLabel(types, unit.unit_type).toLowerCase()} is called and
          nothing else. To change where it sits, use Move on its own screen.
        </p>
      </header>

      {banner ? <RenameBanner banner={banner} unit={unit} onApply={applyOverTheirs} /> : null}

      <form className="unit-rename-form" onSubmit={handleSubmit} noValidate>
        <TextField
          label="Name"
          required
          value={name}
          disabled={submitting}
          error={fieldErrors['name']}
          maxLength={200}
          autoComplete="off"
          onChange={(event) => setName(event.target.value)}
        />

        <TextField
          label="Code"
          data
          value={code}
          disabled={submitting}
          error={fieldErrors['code']}
          helper="A short identifier your finance or reporting systems already use. Clear it to remove it."
          autoComplete="off"
          onChange={(event) => setCode(event.target.value)}
        />

        <div className="unit-rename-actions">
          <Button
            type="submit"
            variant="primary"
            pending={submitting}
            pendingLabel="Saving"
            disabled={name.trim() === ''}
          >
            Save name
          </Button>
          <LinkButton to={`/organization/${unit.id}`}>Cancel</LinkButton>
        </div>
      </form>
    </div>
  )
}

function RenameBanner({
  banner,
  unit,
  onApply,
}: {
  banner: Banner
  unit: OrgUnit
  onApply: () => void
}) {
  if (banner.kind === 'conflict') {
    return (
      <Callout
        tone="warning"
        title="Someone else changed this unit first"
        live
        action={
          <div className="unit-rename-conflict-actions">
            <Button variant="primary" size="small" onClick={onApply}>
              Use my name anyway
            </Button>
            <LinkButton size="small" to={`/organization/${unit.id}`}>
              See theirs first
            </LinkButton>
          </div>
        }
      >
        It was renamed by someone else while this screen was open, so nothing was saved. You can
        send your name over the top of theirs, or look at what they changed before deciding.
      </Callout>
    )
  }

  if (banner.kind === 'nothing-changed') {
    return (
      <Callout tone="info" title="Nothing to save" live>
        The name and code are exactly as they were, so there was nothing to send.
      </Callout>
    )
  }

  return (
    <Callout tone="danger" title={banner.title} live>
      {banner.detail}
    </Callout>
  )
}

function BackLink({ to }: { to: string }) {
  return (
    <Link to={to} className="unit-rename-back">
      <ArrowLeftIcon size={14} weight="bold" aria-hidden="true" />
      <span>Back</span>
    </Link>
  )
}

function describeSaveFailure(error: ApiError): Banner {
  if (error.status === 403) {
    return {
      kind: 'message',
      title: 'Your account cannot rename organization units',
      detail: 'Ask an administrator to rename it, or to change what your account can do.',
    }
  }
  if (error.status === 404) {
    return {
      kind: 'message',
      title: 'This unit is no longer here',
      detail: 'It has been removed, probably by someone else. The organization screen has the current structure.',
    }
  }
  if (error.status >= 500) {
    return {
      kind: 'message',
      title: 'The new name was not saved',
      detail: 'The server could not complete this. The failure has been logged; try again in a moment.',
    }
  }
  return {
    kind: 'message',
    title: 'The new name was not saved',
    detail: error.problem.detail ?? error.problem.title,
  }
}
