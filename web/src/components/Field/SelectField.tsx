// ABOUTME: A labelled select built on the Radix primitive, so focus and ARIA come for free.
// ABOUTME: Options are always passed in from reference data, never written into this file.

import * as Select from '@radix-ui/react-select'
import { CaretDownIcon, CheckIcon } from '@phosphor-icons/react'
import { Field } from './Field'
import './SelectField.css'

export interface SelectOption {
  value: string
  label: string
  description?: string | null
}

interface SelectFieldProps {
  label: string
  helper?: string
  error?: string | undefined
  required?: boolean
  value: string
  onValueChange: (value: string) => void
  options: SelectOption[]
  disabled?: boolean
  /** Shown when nothing is chosen yet. Not a substitute for the label. */
  placeholder?: string
  name?: string
}

export function SelectField({
  label,
  helper,
  error,
  required = false,
  value,
  onValueChange,
  options,
  disabled = false,
  placeholder = 'Choose one',
  name,
}: SelectFieldProps) {
  return (
    <Field label={label} helper={helper} error={error} required={required}>
      {({ id, describedBy, invalid }) => (
        <Select.Root value={value} onValueChange={onValueChange} disabled={disabled} name={name}>
          <Select.Trigger
            id={id}
            aria-invalid={invalid || undefined}
            aria-describedby={describedBy}
            className="select-trigger"
          >
            <Select.Value placeholder={placeholder} />
            <Select.Icon>
              <CaretDownIcon size={16} weight="bold" aria-hidden="true" />
            </Select.Icon>
          </Select.Trigger>

          <Select.Portal>
            <Select.Content position="popper" sideOffset={4} className="select-content">
              <Select.Viewport className="select-viewport">
                {options.map((option) => (
                  <Select.Item key={option.value} value={option.value} className="select-item">
                    <span className="select-item-check">
                      <Select.ItemIndicator>
                        <CheckIcon size={14} weight="bold" aria-hidden="true" />
                      </Select.ItemIndicator>
                    </span>
                    <span className="select-item-text">
                      <Select.ItemText>{option.label}</Select.ItemText>
                      {option.description ? (
                        <span className="select-item-description">{option.description}</span>
                      ) : null}
                    </span>
                  </Select.Item>
                ))}
              </Select.Viewport>
            </Select.Content>
          </Select.Portal>
        </Select.Root>
      )}
    </Field>
  )
}
