// ABOUTME: Moving a unit or a clinic to a different home, as its own action with its own confirmation.
// ABOUTME: Only destinations that are actually legal are offered, so the invalid move cannot be asked for.

import { useEffect, useState } from 'react'
import type { ReactNode } from 'react'
import * as Dialog from '@radix-ui/react-dialog'
import { ancestorsOf, possibleClinicParents, possibleNewParents, typeLabel } from '../lib/orgUnits'
import { formatDate } from '../lib/format'
import type { Clinic, OrgUnit, OrgUnitType } from '../lib/types'
import { Button } from '../components/Button/Button'
import { SelectField } from '../components/Field/SelectField'
import { TextField } from '../components/Field/TextField'
import './MoveDialog.css'

/*
 * A move is not an edit, so this is not a field in the rename or the clinic
 * form. The API draws the same line for both subjects: `parent_id` is refused by
 * PATCH on a unit and `org_unit_id` is refused by every write on a clinic, and
 * only the move endpoint will change either, because where something sat is a
 * dated fact that leaves a placement behind rather than a column that gets
 * overwritten.
 *
 * One dialog serves both because the decision is the same one: pick a legal
 * home, say from when. What differs is which homes are legal, and that is the
 * only thing the subject decides here.
 *
 * The destination list is filtered rather than validated. A unit can only sit
 * one level under a parent that accepts units and can never move inside its own
 * subtree; a clinic can only sit under a level whose can_contain_clinics says
 * so. Those destinations are simply absent from the choices. The confirmation
 * below the field then restates the move in a whole sentence, because "Mountain
 * West" alone does not say what is about to happen to whom.
 */

/** Which record is moving. Everything the dialog says is derived from this. */
export type MoveSubject = { kind: 'unit'; unit: OrgUnit } | { kind: 'clinic'; clinic: Clinic }

interface MoveDialogProps {
  subject: MoveSubject
  /** The whole collection, for working out where this may go and naming it. */
  units: OrgUnit[]
  types: OrgUnitType[]
  open: boolean
  onOpenChange: (open: boolean) => void
  trigger: ReactNode
  pending: boolean
  /** A failed attempt, shown inside the dialog rather than behind it. */
  error?: ReactNode
  /** Server messages that belong on a control rather than in the banner. */
  fieldErrors?: { destination?: string | undefined; effectiveFrom?: string | undefined }
  onConfirm: (parentId: string, effectiveFrom: string) => void
}

// The server refuses a date it has not reached yet: the subject's parent is a
// cache of the placement open now, so recording a move that has not happened
// would make that cache describe a tree nobody is working in. Bounding the
// picker states the rule where the choice is made, instead of letting the user
// pick a date and then explaining why it was rejected.
function today() {
  return new Date().toISOString().slice(0, 10)
}

export function MoveDialog({
  subject,
  units,
  types,
  open,
  onOpenChange,
  trigger,
  pending,
  error,
  fieldErrors,
  onConfirm,
}: MoveDialogProps) {
  const [parentId, setParentId] = useState('')
  const [effectiveFrom, setEffectiveFrom] = useState('')

  // A dialog reopened after a cancelled move should not still be holding the
  // half-made decision from last time.
  useEffect(() => {
    if (!open) {
      setParentId('')
      setEffectiveFrom('')
    }
  }, [open])

  const name = subject.kind === 'unit' ? subject.unit.name : subject.clinic.name
  const currentParentId =
    subject.kind === 'unit' ? subject.unit.parent_id : subject.clinic.org_unit_id
  const currentParent = units.find((candidate) => candidate.id === currentParentId)

  /*
   * A clinic that has never been placed is a real state rather than an error,
   * and the words have to differ: it is not moving out of anywhere, so
   * "Move it out of X" would be describing something that never happened.
   */
  const placed = currentParent !== undefined

  const destinations =
    subject.kind === 'unit'
      ? possibleNewParents(subject.unit, units, types)
      : possibleClinicParents(units, types).filter((candidate) => candidate.id !== currentParentId)

  const chosen = destinations.find((candidate) => candidate.id === parentId)

  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Trigger asChild>{trigger}</Dialog.Trigger>
      <Dialog.Portal>
        <Dialog.Overlay className="dialog-overlay" />
        <Dialog.Content
          className="dialog-content move-dialog"
          onInteractOutside={(event) => {
            if (pending) event.preventDefault()
          }}
        >
          <Dialog.Title className="dialog-title">
            {placed ? 'Move' : 'Place'} {name}
          </Dialog.Title>
          <Dialog.Description className="dialog-description">
            {currentParent
              ? `${name} sits inside ${currentParent.name} today. Moving it records the change with a date, so the old placement stays in its history.`
              : `${name} does not sit inside anything yet. Placing it records the change with a date, so its history starts from the day you choose.`}
          </Dialog.Description>

          {destinations.length === 0 ? (
            /* No article in front of the level's label. "A Area" is what naming
               a level from reference data does to a hand-written sentence, and
               "this Area" reads correctly whatever an administrator calls it. */
            <p className="move-dialog-nowhere">{describeNowhere(subject, types)}</p>
          ) : (
            <div className="move-dialog-fields">
              <SelectField
                label={placed ? 'New home' : 'Home'}
                required
                value={parentId}
                onValueChange={setParentId}
                placeholder={placed ? 'Choose where it moves to' : 'Choose where it goes'}
                disabled={pending}
                error={fieldErrors?.destination}
                options={destinations.map((candidate) => ({
                  value: candidate.id,
                  label: candidate.name,
                  description: describePlace(candidate, units, types),
                }))}
              />

              <TextField
                label="Effective from"
                type="date"
                data
                value={effectiveFrom}
                max={today()}
                disabled={pending}
                error={fieldErrors?.effectiveFrom}
                helper={
                  placed
                    ? 'The date the move takes effect, not in the future. Leave it blank for today.'
                    : 'The date the placement takes effect, not in the future. Leave it blank for today.'
                }
                onChange={(event) => setEffectiveFrom(event.target.value)}
              />

              <p className="move-dialog-summary" aria-live="polite">
                {chosen
                  ? placed
                    ? `${name} moves out of ${currentParent.name} and into ${chosen.name}, effective ${effectiveFrom ? formatDate(effectiveFrom) : 'today'}.`
                    : `${name} is placed inside ${chosen.name}, effective ${effectiveFrom ? formatDate(effectiveFrom) : 'today'}.`
                  : placed
                    ? 'Choose a new home to see what will change.'
                    : 'Choose a home to see what will change.'}
              </p>
            </div>
          )}

          {error ? <div className="dialog-error">{error}</div> : null}

          {/* With nowhere to go there is no action to offer, so the dialog is a
              way out rather than a filled button that cannot be pressed. */}
          <div className="dialog-actions">
            <Dialog.Close asChild>
              <Button variant="secondary" disabled={pending}>
                {destinations.length === 0 ? 'Close' : 'Cancel'}
              </Button>
            </Dialog.Close>
            {destinations.length > 0 ? (
              <Button
                variant="primary"
                disabled={!chosen}
                pending={pending}
                pendingLabel={placed ? 'Moving' : 'Placing'}
                onClick={() => {
                  if (chosen) onConfirm(chosen.id, effectiveFrom)
                }}
              >
                {placed ? 'Move it' : 'Place it'}
              </Button>
            ) : null}
          </div>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  )
}

/** Why there is no choice to make, in terms of the level that is missing. */
function describeNowhere(subject: MoveSubject, types: OrgUnitType[]): string {
  if (subject.kind === 'unit') {
    return `There is nowhere else for this to go. Every unit that could hold this ${typeLabel(types, subject.unit.unit_type)} is either its current home already or sits inside it. Add another one first, then come back.`
  }
  return 'There is nowhere else for this clinic to go. Every unit at a level that can hold clinics is either its current home already or is retired. Ask an administrator to add one, then come back.'
}

/** "Area, inside Crescendo" -- enough to tell two similarly named units apart. */
function describePlace(unit: OrgUnit, units: OrgUnit[], types: OrgUnitType[]): string {
  const above = ancestorsOf(unit, units)
  const label = typeLabel(types, unit.unit_type)
  return above.length === 0 ? label : `${label}, inside ${above.map((one) => one.name).join(' / ')}`
}
