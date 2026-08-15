// ABOUTME: The sign-in screen, including the message shown when a session has lapsed.
// ABOUTME: A failed attempt says nothing about whether the account exists. That is deliberate.

import { useEffect, useState } from 'react'
import type { FormEvent } from 'react'
import { Navigate, useLocation, useNavigate } from 'react-router-dom'
import { BuildingsIcon } from '@phosphor-icons/react'
import { useAuth } from '../../app/AuthProvider'
import { ApiError } from '../../lib/api'
import { Button } from '../../components/Button/Button'
import { Callout } from '../../components/Callout/Callout'
import { TextField } from '../../components/Field/TextField'
import { ThemeToggle } from '../../components/ThemeToggle/ThemeToggle'
import './SignIn.css'

/*
 * The API answers every failed sign-in identically on purpose: an attacker must
 * not learn from the response whether an address has an account, whether the
 * password was wrong, or whether the account is locked. A friendlier message
 * here would undo that, so this screen repeats what the server said and adds
 * nothing.
 */
const GENERIC_FAILURE = 'Those credentials are not valid.'

interface LocationState {
  from?: string
}

export function SignIn() {
  const { status, reason, signIn } = useAuth()
  const location = useLocation()
  const navigate = useNavigate()

  const [email, setEmail] = useState('')
  const [password, setPassword] = useState('')
  const [submitting, setSubmitting] = useState(false)
  const [failure, setFailure] = useState<{ title: string; detail: string } | null>(null)

  const from = (location.state as LocationState | null)?.from
  const destination = from && from !== '/sign-in' ? from : '/clinics'

  useEffect(() => {
    document.title = 'Sign in - Crescendo'
  }, [])

  if (status === 'signed-in') {
    return <Navigate to={destination} replace />
  }

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (submitting) return

    setSubmitting(true)
    setFailure(null)

    try {
      await signIn(email, password)
      navigate(destination, { replace: true })
    } catch (error) {
      setFailure(describeFailure(error))
      // The address is almost never the mistake, so it stays. Clearing the
      // password is standard and stops a second attempt sending the same
      // wrong one by accident.
      setPassword('')
    } finally {
      setSubmitting(false)
    }
  }

  return (
    <div className="signin">
      <div className="signin-corner">
        <ThemeToggle />
      </div>

      <main className="signin-card">
        <div className="signin-brand">
          <span className="signin-brand-mark" aria-hidden="true">
            <BuildingsIcon size={20} weight="bold" />
          </span>
          <span className="signin-brand-name">Crescendo</span>
        </div>

        <h1 className="signin-heading">Sign in</h1>
        <p className="signin-subheading">Clinic records for operations staff.</p>

        {reason === 'expired' ? (
          <div className="signin-notice">
            <Callout tone="info" title="You were signed out after a period of inactivity">
              Sign in again and you will go straight back to what you were doing. Anything you had
              typed is still there.
            </Callout>
          </div>
        ) : null}

        {failure ? (
          <div className="signin-notice">
            <Callout tone="danger" title={failure.title} live>
              {failure.detail}
            </Callout>
          </div>
        ) : null}

        <form className="signin-form" onSubmit={handleSubmit} noValidate>
          <TextField
            label="Work email"
            type="email"
            name="email"
            required
            autoComplete="username"
            autoFocus
            value={email}
            onChange={(event) => setEmail(event.target.value)}
          />

          <TextField
            label="Password"
            type="password"
            name="password"
            required
            autoComplete="current-password"
            value={password}
            onChange={(event) => setPassword(event.target.value)}
          />

          <Button
            type="submit"
            variant="primary"
            pending={submitting}
            pendingLabel="Signing in"
            disabled={submitting}
          >
            Sign in
          </Button>
        </form>

        <p className="signin-help">
          Accounts are created by an administrator. If you cannot get in, ask whoever manages
          Crescendo at your site to check your account.
        </p>
      </main>
    </div>
  )
}

function describeFailure(error: unknown): { title: string; detail: string } {
  if (!(error instanceof ApiError)) {
    return {
      title: 'Crescendo could not be reached',
      detail: 'Check your network connection and try again.',
    }
  }

  if (error.status === 401) {
    return { title: 'That did not sign you in', detail: error.problem.detail ?? GENERIC_FAILURE }
  }

  if (error.status === 429) {
    return {
      title: 'Too many attempts',
      detail:
        error.problem.detail ?? 'Wait a minute before trying again, then use the same details.',
    }
  }

  if (error.status >= 500) {
    return {
      title: 'Crescendo is having trouble',
      detail: 'The server could not complete the sign-in. Try again shortly.',
    }
  }

  return { title: 'That did not sign you in', detail: error.problem.detail ?? GENERIC_FAILURE }
}
