// ABOUTME: The label, helper and error scaffolding every form control in the app shares.
// ABOUTME: Wiring aria-describedby and aria-invalid here means no control can forget it.

import { useId } from 'react'
import type { ReactNode } from 'react'
import { WarningCircleIcon } from '@phosphor-icons/react'
import './Field.css'

export interface FieldRenderProps {
  id: string
  describedBy: string | undefined
  invalid: boolean
}

interface FieldProps {
  label: string
  /** Format guidance, in the markup so it is read out, never a placeholder. */
  helper?: ReactNode
  /** A server or client validation message. Rendered below the control. */
  error?: string | undefined
  required?: boolean
  children: (props: FieldRenderProps) => ReactNode
}

export function Field({ label, helper, error, required = false, children }: FieldProps) {
  const base = useId()
  const id = `${base}-control`
  const helperId = helper ? `${base}-helper` : undefined
  const errorId = error ? `${base}-error` : undefined
  const describedBy = [helperId, errorId].filter(Boolean).join(' ') || undefined

  return (
    <div className="field">
      {/* The separator is a text node between the spans, not a leading space
          inside one. Accessible-name computation trims each node before joining
          them, so a space tucked inside the span disappears and the name comes
          out as "Level(required)". */}
      <label className="field-label" htmlFor={id}>
        {label}{' '}
        {required ? (
          <span className="field-required">(required)</span>
        ) : (
          <span className="field-optional">(optional)</span>
        )}
      </label>

      {helper ? (
        <p className="field-helper" id={helperId}>
          {helper}
        </p>
      ) : null}

      {children({ id, describedBy, invalid: Boolean(error) })}

      {error ? (
        <p className="field-error" id={errorId}>
          <WarningCircleIcon size={16} weight="bold" aria-hidden="true" />
          <span>{error}</span>
        </p>
      ) : null}
    </div>
  )
}
