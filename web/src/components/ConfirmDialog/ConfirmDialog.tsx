// ABOUTME: A modal confirmation for actions that cannot be undone.
// ABOUTME: Radix owns the focus trap, the escape key and the return of focus on close.

import * as Dialog from '@radix-ui/react-dialog'
import type { ReactNode } from 'react'
import { Button } from '../Button/Button'
import './ConfirmDialog.css'

interface ConfirmDialogProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  /*
   * The control that opens this, rendered through Dialog.Trigger. Radix returns
   * focus to the trigger when the dialog closes, and with no trigger it has
   * nowhere to return it to: focus falls to the document body and a keyboard
   * user loses their place entirely.
   */
  trigger: ReactNode
  title: string
  description: ReactNode
  confirmLabel: string
  pendingLabel: string
  pending?: boolean
  /**
   * Set when the action cannot be taken yet and the description says why. The
   * dialog still opens: the explanation is the point, and it is read out on
   * open, which a greyed-out trigger with no words next to it never is.
   */
  confirmDisabled?: boolean
  /** An error from the attempt, shown in the dialog rather than behind it. */
  error?: ReactNode
  onConfirm: () => void
}

export function ConfirmDialog({
  open,
  onOpenChange,
  trigger,
  title,
  description,
  confirmLabel,
  pendingLabel,
  pending = false,
  confirmDisabled = false,
  error,
  onConfirm,
}: ConfirmDialogProps) {
  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Trigger asChild>{trigger}</Dialog.Trigger>
      <Dialog.Portal>
        <Dialog.Overlay className="dialog-overlay" />
        <Dialog.Content
          className="dialog-content"
          // A half-finished write is not something to lose to a stray click.
          onInteractOutside={(event) => {
            if (pending) event.preventDefault()
          }}
        >
          <Dialog.Title className="dialog-title">{title}</Dialog.Title>
          <Dialog.Description className="dialog-description">{description}</Dialog.Description>

          {error ? <div className="dialog-error">{error}</div> : null}

          <div className="dialog-actions">
            <Dialog.Close asChild>
              <Button variant="secondary" disabled={pending}>
                Keep it
              </Button>
            </Dialog.Close>
            <Button
              variant="danger"
              disabled={confirmDisabled}
              pending={pending}
              pendingLabel={pendingLabel}
              onClick={onConfirm}
            >
              {confirmLabel}
            </Button>
          </div>
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  )
}
