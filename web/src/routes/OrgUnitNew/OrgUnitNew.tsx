// ABOUTME: Adding a unit. The parent is chosen first and the level follows from it.
// ABOUTME: One idempotency key per attempt the server never saw, so a retry cannot double up.

import { useEffect, useMemo, useRef, useState } from 'react'
import { useNavigate, useSearchParams } from 'react-router-dom'
import { ArrowClockwiseIcon, ArrowLeftIcon, ProhibitIcon } from '@phosphor-icons/react'
import { Link } from 'react-router-dom'
import { useAuth } from '../../app/AuthProvider'
import { useOrgUnitTypes } from '../../app/OrgUnitTypesProvider'
import { ApiError } from '../../lib/api'
import {
  activeTypes,
  ancestorsOf,
  childTypesOf,
  createOrgUnit,
  listOrgUnits,
  newIdempotencyKey,
  orgUnitsPath,
  possibleParents,
  typeLabel,
} from '../../lib/orgUnits'
import { can } from '../../lib/types'
import type { OrgUnit, OrgUnitType } from '../../lib/types'
import { Button, LinkButton } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { SelectField } from '../../components/Field/SelectField'
import { TextField } from '../../components/Field/TextField'
import { Skeleton, SkeletonRegion } from '../../components/Skeleton/Skeleton'
import './OrgUnitNew.css'

/*
 * WHY THE LEVEL IS NOT A FIELD YOU FILL IN
 *
 * The obvious form asks for a level and a parent and then checks the pair,
 * because a market under the organization is a request the server refuses. But
 * the levels form a ladder with a fixed depth each, so once the parent is known
 * the level below it is determined. Asking for the parent first and deriving
 * the level makes that whole class of mismatch unrepresentable rather than
 * validated, which is the cheaper kind of correctness.
 *
 * It stays general: if the reference data ever puts two levels at the same
 * depth, the derived answer becomes ambiguous and the form asks, showing only
 * the levels that could actually sit there.
 */

export function OrgUnitNew() {
  const navigate = useNavigate()
  const { user } = useAuth()
  const { types, loading: typesLoading, error: typesError, reload: reloadTypes } = useOrgUnitTypes()
  const [searchParams] = useSearchParams()

  const [units, setUnits] = useState<OrgUnit[]>([])
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState<Error | null>(null)
  const [attempt, setAttempt] = useState(0)

  const [parentId, setParentId] = useState(searchParams.get('parent') ?? '')
  const [unitType, setUnitType] = useState('')
  const [name, setName] = useState('')
  const [code, setCode] = useState('')
  const [effectiveFrom, setEffectiveFrom] = useState('')

  const [submitting, setSubmitting] = useState(false)
  const [fieldErrors, setFieldErrors] = useState<Record<string, string>>({})
  const [banner, setBanner] = useState<{ title: string; detail: string } | null>(null)

  /*
   * Held across attempts. If a create times out the unit may already exist, and
   * the same key on the retry returns that unit rather than adding a second one
   * beside it. It is replaced only once the server has answered with a refusal,
   * because the next attempt carries a different body.
   */
  const idempotencyKey = useRef(newIdempotencyKey())

  const allowed = can(user, 'can_manage_org_units')

  useEffect(() => {
    document.title = 'New organization unit - Crescendo'
  }, [])

  useEffect(() => {
    if (!allowed) {
      setLoading(false)
      return
    }

    const controller = new AbortController()
    let active = true

    setLoading(true)
    setLoadError(null)

    listOrgUnits(orgUnitsPath(), controller.signal)
      .then((found) => {
        if (!active) return
        setUnits(found)
        setLoading(false)
      })
      .catch((caught: unknown) => {
        if (!active || controller.signal.aborted) return
        setUnits([])
        setLoadError(
          caught instanceof Error ? caught : new Error('The organization could not be loaded.'),
        )
        setLoading(false)
      })

    return () => {
      active = false
      controller.abort()
    }
  }, [allowed, attempt])

  const parents = useMemo(() => possibleParents(units, types), [units, types])
  const parent = parents.find((candidate) => candidate.id === parentId)

  // The levels this parent could hold. One is the normal case and is derived
  // rather than asked for; more than one is asked for, from this list only.
  const candidateLevels: OrgUnitType[] = useMemo(
    () => (parent ? childTypesOf(types, parent) : []),
    [parent, types],
  )

  const rootLevels = useMemo(
    () => activeTypes(types).filter((type) => type.is_root && !type.requires_parent),
    [types],
  )

  // With nothing in the collection there is no parent to choose, so the only
  // thing that can be created is whatever the reference data calls the root.
  const seedingRoot = units.length === 0 && rootLevels.length > 0
  const levels = seedingRoot ? rootLevels : candidateLevels
  const derivedLevel = levels.length === 1 ? levels[0] : levels.find((one) => one.code === unitType)

  if (!allowed) {
    return (
      <EmptyState
        icon={ProhibitIcon}
        title="Your account cannot add organization units"
        description="Changing the organization needs a role with manage access. Ask an administrator if you think that is wrong."
        action={<LinkButton to="/organization">Back to the organization</LinkButton>}
      />
    )
  }

  async function handleSubmit(event: React.FormEvent) {
    event.preventDefault()

    /*
     * Checked here rather than by grey-ing out the button. A submit control that
     * does nothing and says nothing leaves someone pressing it with no idea what
     * is missing; a message on the field that is missing says exactly what.
     */
    const level = derivedLevel
    const problems: Record<string, string> = {}
    if (!seedingRoot && parentId === '') {
      problems['parent_id'] = 'Choose where this unit sits.'
    }
    if (!level) {
      problems['unit_type'] = 'Choose the level for this unit.'
    }
    if (name.trim() === '') {
      problems['name'] = 'Give this unit a name.'
    }
    if (Object.keys(problems).length > 0 || !level) {
      setFieldErrors(problems)
      setBanner(null)
      return
    }

    setSubmitting(true)
    setFieldErrors({})
    setBanner(null)

    try {
      const created = await createOrgUnit(
        {
          unit_type: level.code,
          name: name.trim(),
          code: code.trim() === '' ? null : code.trim(),
          parent_id: seedingRoot ? null : parentId,
          ...(effectiveFrom ? { effective_from: effectiveFrom } : {}),
        },
        idempotencyKey.current,
      )
      navigate(`/organization/${created.data.id}`, { replace: true })
    } catch (caught) {
      if (caught instanceof ApiError) {
        // The server saw this and turned it down, so the next attempt carries a
        // different body and needs a key of its own.
        if (caught.status >= 400 && caught.status < 500) {
          idempotencyKey.current = newIdempotencyKey()
        }
        const perField = caught.fieldErrors()
        setFieldErrors(perField)
        setBanner(Object.keys(perField).length > 0 ? null : describeCreateFailure(caught))
      } else {
        setBanner({
          title: 'The unit was not added',
          detail:
            'Crescendo could not be reached. Everything you typed is still here; check your connection and try again.',
        })
      }
      setSubmitting(false)
    }
  }

  if (loading || typesLoading) {
    return (
      <SkeletonRegion label="Loading the new unit form">
        <div className="unit-new-skeleton">
          <Skeleton width="16rem" height="1.75rem" />
          <Skeleton width="100%" height="20rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  if (loadError || typesError) {
    return (
      <div className="unit-new">
        <BackLink />
        <Callout
          tone="danger"
          title="The form could not be prepared"
          live
          action={
            <Button
              icon={<ArrowClockwiseIcon size={14} weight="bold" />}
              onClick={() => {
                setAttempt((current) => current + 1)
                reloadTypes()
              }}
            >
              Try again
            </Button>
          }
        >
          Crescendo could not read the current organization, so it cannot offer you a place to put a
          new unit. Try again, and tell an administrator if it keeps happening.
        </Callout>
      </div>
    )
  }

  if (!seedingRoot && parents.length === 0) {
    return (
      <div className="unit-new">
        <BackLink />
        <Callout tone="warning" title="There is nowhere to put a new unit">
          Every unit in the organization is already at the last level, so nothing can sit inside
          them. Add a level to the organization's configuration first, or retire a unit and rebuild
          the branch.
        </Callout>
      </div>
    )
  }

  return (
    <div className="unit-new">
      <BackLink />

      <header className="unit-new-header">
        <h1 className="unit-new-title">New organization unit</h1>
        <p className="unit-new-subtitle">
          {seedingRoot
            ? 'Nothing exists yet, so this first unit sits at the top and everything else will hang below it.'
            : 'Choose where the unit goes and its level follows, because each level sits at a fixed depth.'}
        </p>
      </header>

      {banner ? (
        <Callout tone="danger" title={banner.title} live>
          {banner.detail}
        </Callout>
      ) : null}

      <form className="unit-new-form" onSubmit={handleSubmit} noValidate>
        {seedingRoot ? null : (
          <SelectField
            label="Goes inside"
            required
            value={parentId}
            onValueChange={(next) => {
              setParentId(next)
              // The level is derived from the parent, so a level chosen against
              // the old parent must not survive the change.
              setUnitType('')
            }}
            placeholder="Choose where it sits"
            disabled={submitting}
            error={fieldErrors['parent_id']}
            helper="Everything except the top of the organization sits inside something."
            options={parents.map((candidate) => ({
              value: candidate.id,
              label: candidate.name,
              description: describePlace(candidate, units, types),
            }))}
          />
        )}

        {levels.length > 1 ? (
          <SelectField
            label="Level"
            required
            value={unitType}
            onValueChange={setUnitType}
            placeholder="Choose the level"
            disabled={submitting}
            error={fieldErrors['unit_type']}
            helper="More than one level can sit here, so this one has to be said."
            options={levels.map((level) => ({
              value: level.code,
              label: level.label,
              description: level.description,
            }))}
          />
        ) : (
          <div className="unit-new-derived">
            <span className="unit-new-derived-label">Level</span>
            {derivedLevel ? (
              <>
                <span className="unit-new-derived-value">{derivedLevel.label}</span>
                {derivedLevel.description ? (
                  <span className="unit-new-derived-note">{derivedLevel.description}</span>
                ) : null}
              </>
            ) : (
              <span className="unit-new-derived-note">
                Choose where the unit goes and its level appears here.
              </span>
            )}
            {fieldErrors['unit_type'] ? (
              <span className="unit-new-derived-error" role="alert">
                {fieldErrors['unit_type']}
              </span>
            ) : null}
          </div>
        )}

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
          helper="A short identifier your finance or reporting systems already use, if there is one."
          autoComplete="off"
          onChange={(event) => setCode(event.target.value)}
        />

        <TextField
          label="Effective from"
          type="date"
          data
          value={effectiveFrom}
          disabled={submitting}
          error={fieldErrors['effective_from']}
          helper="The date this unit starts sitting where you put it. Leave it blank for today."
          onChange={(event) => setEffectiveFrom(event.target.value)}
        />

        <div className="unit-new-actions">
          <Button type="submit" variant="primary" pending={submitting} pendingLabel="Adding">
            Add unit
          </Button>
          <LinkButton to="/organization">Cancel</LinkButton>
        </div>
      </form>
    </div>
  )
}

function BackLink() {
  return (
    <Link to="/organization" className="unit-new-back">
      <ArrowLeftIcon size={14} weight="bold" aria-hidden="true" />
      <span>The whole organization</span>
    </Link>
  )
}

function describePlace(unit: OrgUnit, units: OrgUnit[], types: OrgUnitType[]): string {
  const above = ancestorsOf(unit, units)
  const label = typeLabel(types, unit.unit_type)
  return above.length === 0 ? label : `${label}, inside ${above.map((one) => one.name).join(' / ')}`
}

function describeCreateFailure(error: ApiError): { title: string; detail: string } {
  if (error.status === 403) {
    return {
      title: 'Your account cannot add organization units',
      detail: 'Ask an administrator to add it, or to change what your account can do.',
    }
  }
  if (error.status === 409) {
    return {
      title: 'That unit already exists',
      detail: 'Another unit with these details is already in the organization. Open it from the organization screen rather than adding a second.',
    }
  }
  if (error.status >= 500) {
    return {
      title: 'The unit was not added',
      detail: 'The server could not complete this. The failure has been logged; try again in a moment.',
    }
  }
  return {
    title: 'The unit was not added',
    detail: error.problem.detail ?? error.problem.title,
  }
}
