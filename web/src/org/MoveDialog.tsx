// ABOUTME: Moving a unit to a different parent, as its own action with its own confirmation.
// ABOUTME: Only destinations that are actually legal are offered, so the invalid move cannot be asked for.

import { useEffect, useState } from 'react'
import type { ReactNode } from 'react'
import * as Dialog from '@radix-ui/react-dialog'
import { ancestorsOf, possibleNewParents, typeLabel } from '../lib/orgUnits'
import { formatDate } from '../lib/format'
import type { OrgUnit, OrgUnitType } from '../lib/types'
import { Button } from '../components/Button/Button'
import { SelectField } from '../components/Field/SelectField'
import { TextField } from '../components/Field/TextField'
import './MoveDialog.css'

/*
 * A move is not an edit, so this is not a field in the rename form. The API
 * draws the same line: `parent_id` is refused by PATCH and only the move
 * endpoint will change it, because where something sat is a dated fact that
 * leaves a placement behind rather than a column that gets overwritten.
 *
 * The destination list is filtered rather than validated. A unit can only sit
 * one level under a parent that accepts units, and it can never move inside its
 * own subtree, so those destinations are simply absent from the choices. The
 * confirmation below the field then restates the move in a whole sentence,
 * because "Mountain West" alone does not say what is about to happen to whom.
 */

interface MoveDialogProps {
  unit: OrgUnit
  /** The whole collection, for working out where this may go and naming it. */
  units: OrgUnit[]
  types: OrgUnitType[]
  open: boolean
  onOpenChange: (open: boolean) => void
  trigger: ReactNode
  pending: boolean
  /** A failed attempt, shown inside the dialog rather than behind it. */
  error?: ReactNode
  onConfirm: (parentId: string, effectiveFrom: string) => void
}

export function MoveDialog({
  unit,
  units,
  types,
  open,
  onOpenChange,
  trigger,
  pending,
  error,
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

  const destinations = possibleNewParents(unit, units, types)
  const chosen = destinations.find((candidate) => candidate.id === parentId)
  const currentParent = units.find((candidate) => candidate.id === unit.parent_id)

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
          <Dialog.Title className="dialog-title">Move {unit.name}</Dialog.Title>
          <Dialog.Description className="dialog-description">
            {currentParent
              ? `${unit.name} sits inside ${currentParent.name} today. Moving it records the change with a date, so the old placement stays in its history.`
              : 'Moving this unit records the change with a date, so the old placement stays in its history.'}
          </Dialog.Description>

          {destinations.length === 0 ? (
            /* No article in front of the level's label. "A Area" is what naming
               a level from reference data does to a hand-written sentence, and
               "this Area" reads correctly whatever an administrator calls it. */
            <p className="move-dialog-nowhere">
              There is nowhere else for this to go. Every unit that could hold this{' '}
              {typeLabel(types, unit.unit_type)} is either its current home already or sits inside
              it. Add another one first, then come back.
            </p>
          ) : (
            <div className="move-dialog-fields">
              <SelectField
                label="New home"
                required
                value={parentId}
                onValueChange={setParentId}
                placeholder="Choose where it moves to"
                disabled={pending}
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
                disabled={pending}
                helper="The date the move takes effect. Leave it blank for today."
                onChange={(event) => setEffectiveFrom(event.target.value)}
              />

              <p className="move-dialog-summary" aria-live="polite">
                {chosen
                  ? `${unit.name} moves ${currentParent ? `out of ${currentParent.name} and ` : ''}into ${chosen.name}, effective ${effectiveFrom ? formatDate(effectiveFrom) : 'today'}.`
                  : 'Choose a new home to see what will change.'}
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
                pendingLabel="Moving"
                onClick={() => {
                  if (chosen) onConfirm(chosen.id, effectiveFrom)
                }}
              >
                Move it
              </Button>
            ) : null}
          </div>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  )
}

/** "Area, inside Crescendo" -- enough to tell two similarly named units apart. */
function describePlace(unit: OrgUnit, units: OrgUnit[], types: OrgUnitType[]): string {
  const above = ancestorsOf(unit, units)
  const label = typeLabel(types, unit.unit_type)
  return above.length === 0 ? label : `${label}, inside ${above.map((one) => one.name).join(' / ')}`
}
