// ABOUTME: A single-line text input with its label, helper text and error message.
// ABOUTME: The label is a real label element; there is no placeholder-as-label anywhere.

import type { ComponentPropsWithoutRef, ReactNode } from 'react'
import { Field } from './Field'

type NativeInputProps = Omit<
  ComponentPropsWithoutRef<'input'>,
  'id' | 'aria-invalid' | 'aria-describedby' | 'className'
>

interface TextFieldProps extends NativeInputProps {
  label: string
  helper?: ReactNode
  error?: string | undefined
  /** Renders the value in the mono face: identifiers, numbers, times, dates. */
  data?: boolean
}

export function TextField({ label, helper, error, data = false, ...rest }: TextFieldProps) {
  return (
    <Field label={label} helper={helper} error={error} required={rest.required}>
      {({ id, describedBy, invalid }) => (
        <input
          {...rest}
          id={id}
          aria-invalid={invalid || undefined}
          aria-describedby={describedBy}
          className={data ? 'field-input field-input-data' : 'field-input'}
        />
      )}
    </Field>
  )
}
