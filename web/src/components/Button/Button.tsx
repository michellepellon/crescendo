// ABOUTME: The one button in the app, in four weights plus a pending state.
// ABOUTME: A pending button keeps its width and announces itself rather than spinning.

import type { ComponentPropsWithRef, MouseEvent, ReactNode } from 'react'
import { Link } from 'react-router-dom'
import './Button.css'

export type ButtonVariant = 'primary' | 'secondary' | 'ghost' | 'danger'
export type ButtonSize = 'medium' | 'small'

interface ButtonProps extends Omit<ComponentPropsWithRef<'button'>, 'className'> {
  variant?: ButtonVariant
  size?: ButtonSize
  /** Swaps the label and blocks the click while a write is in flight. */
  pending?: boolean
  pendingLabel?: string
  icon?: ReactNode
}

export function Button({
  variant = 'secondary',
  size = 'medium',
  pending = false,
  pendingLabel,
  icon,
  children,
  disabled,
  type = 'button',
  ...rest
}: ButtonProps) {
  return (
    <button
      {...rest}
      type={type}
      // Left focusable on purpose: taking focus away from a button the moment it
      // is pressed strands a keyboard user with no idea where they now are.
      disabled={disabled}
      aria-disabled={pending || undefined}
      aria-busy={pending || undefined}
      onClick={pending ? preventClick : rest.onClick}
      className={`button button-${variant} button-${size}`}
    >
      {icon ? (
        <span className="button-icon" aria-hidden="true">
          {icon}
        </span>
      ) : null}
      <span>{pending && pendingLabel ? pendingLabel : children}</span>
    </button>
  )
}

function preventClick(event: MouseEvent<HTMLButtonElement>): void {
  event.preventDefault()
  event.stopPropagation()
}

interface LinkButtonProps {
  to: string
  variant?: ButtonVariant
  size?: ButtonSize
  icon?: ReactNode
  children: ReactNode
}

/**
 * Navigation that looks like a button. A real anchor, so middle-click, "open in
 * new tab" and the browser's own link handling all behave, which a button
 * pretending to be a link takes away.
 */
export function LinkButton({
  to,
  variant = 'secondary',
  size = 'medium',
  icon,
  children,
}: LinkButtonProps) {
  return (
    <Link to={to} className={`button button-${variant} button-${size}`}>
      {icon ? (
        <span className="button-icon" aria-hidden="true">
          {icon}
        </span>
      ) : null}
      <span>{children}</span>
    </Link>
  )
}
