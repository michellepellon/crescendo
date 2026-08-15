// ABOUTME: Sign-in behaviour: success, the deliberately generic failure, keyboard submission.
// ABOUTME: Asserts on what a person sees and hears, not on component internals.

import { describe, expect, it } from 'vitest'
import { screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  jsonResponse,
  makeClinic,
  mockFetch,
  problemResponse,
  renderApp,
  STATUSES,
} from '../../test/helpers'

// A fresh Response per call. A body can only be read once, and these are reused.
const unauthenticated = () =>
  problemResponse({
    type: 'https://api.crescendoaba.com/problems/unauthenticated',
    title: 'Not signed in.',
    status: 401,
    detail: 'Those credentials are not valid.',
  })

describe('signing in', () => {
  it('sends the address and password, then shows the clinic list', async () => {
    const user = userEvent.setup()
    let signedIn = false

    const fetchMock = mockFetch([
      {
        path: '/v1/me',
        respond: () => (signedIn ? jsonResponse(ADMINISTRATOR) : unauthenticated()),
      },
      {
        method: 'POST',
        path: '/v1/auth/session',
        respond: () => {
          signedIn = true
          return jsonResponse(ADMINISTRATOR, { status: 201 })
        },
      },
      { path: '/v1/clinic-statuses', respond: () => jsonResponse({ data: STATUSES }) },
      {
        path: '/v1/clinics',
        respond: () => jsonResponse({ data: [makeClinic({ name: 'Cedar Park Center' })] }),
      },
    ])

    renderApp('/sign-in')

    await user.type(await screen.findByLabelText(/work email/i), 'r.okafor@clinics.example')
    await user.type(screen.getByLabelText(/password/i), 'correct horse battery staple')
    await user.click(screen.getByRole('button', { name: /^sign in$/i }))

    expect(await screen.findByRole('heading', { name: 'Clinics' })).toBeInTheDocument()
    expect(await screen.findByRole('link', { name: 'Cedar Park Center' })).toBeInTheDocument()

    const [attempt] = fetchMock.callsTo('/v1/auth/session', 'POST')
    expect(attempt?.body).toEqual({
      email: 'r.okafor@clinics.example',
      password: 'correct horse battery staple',
    })
    // The session is a cookie. Nothing may be stashed where script can read it.
    expect(localStorage.getItem('crescendo.session')).toBeNull()
    expect(attempt?.headers.get('Authorization')).toBeNull()
  })

  it('gives one generic message that does not say whether the account exists', async () => {
    const user = userEvent.setup()

    mockFetch([
      { path: '/v1/me', respond: unauthenticated },
      { method: 'POST', path: '/v1/auth/session', respond: unauthenticated },
    ])

    renderApp('/sign-in')

    await user.type(await screen.findByLabelText(/work email/i), 'nobody@clinics.example')
    await user.type(screen.getByLabelText(/password/i), 'not the password')
    await user.click(screen.getByRole('button', { name: /^sign in$/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('Those credentials are not valid.')
    expect(alert.textContent).not.toMatch(/no account|not found|unknown|locked|deactivated/i)

    // The address survives a failed attempt; the password does not.
    expect(screen.getByLabelText(/work email/i)).toHaveValue('nobody@clinics.example')
    expect(screen.getByLabelText(/password/i)).toHaveValue('')
  })

  it('submits from the keyboard alone', async () => {
    const user = userEvent.setup()
    let signedIn = false

    const fetchMock = mockFetch([
      {
        path: '/v1/me',
        respond: () => (signedIn ? jsonResponse(ADMINISTRATOR) : unauthenticated()),
      },
      {
        method: 'POST',
        path: '/v1/auth/session',
        respond: () => {
          signedIn = true
          return jsonResponse(ADMINISTRATOR, { status: 201 })
        },
      },
      { path: '/v1/clinic-statuses', respond: () => jsonResponse({ data: STATUSES }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp('/sign-in')

    // The email field takes focus on arrival, so a keyboard user starts typing
    // without hunting for it.
    await waitFor(() => expect(screen.getByLabelText(/work email/i)).toHaveFocus())
    await user.keyboard('r.okafor@clinics.example')

    await user.tab()
    expect(screen.getByLabelText(/password/i)).toHaveFocus()
    await user.keyboard('correct horse battery staple{Enter}')

    await waitFor(() => expect(fetchMock.callsTo('/v1/auth/session', 'POST')).toHaveLength(1))
  })

  it('labels both fields and never uses a placeholder as the label', async () => {
    mockFetch([{ path: '/v1/me', respond: unauthenticated }])
    renderApp('/sign-in')

    const email = await screen.findByLabelText(/work email/i)
    const password = screen.getByLabelText(/password/i)

    expect(email.tagName).toBe('INPUT')
    expect(email).not.toHaveAttribute('placeholder')
    expect(password).not.toHaveAttribute('placeholder')
    expect(password).toHaveAttribute('type', 'password')
    expect(password).toHaveAttribute('autocomplete', 'current-password')
  })
})

describe('a session that ends while the app is open', () => {
  it('routes to sign-in and explains it without alarm', async () => {
    const user = userEvent.setup()
    let sessionAlive = true

    mockFetch([
      {
        path: '/v1/me',
        respond: () => (sessionAlive ? jsonResponse(ADMINISTRATOR) : unauthenticated()),
      },
      { path: '/v1/clinic-statuses', respond: () => jsonResponse({ data: STATUSES }) },
      // The idle window lapses between the first page and the next one. Listed
      // first because the plain path below would otherwise swallow it.
      { path: /\/v1\/clinics\?cursor=/, respond: unauthenticated },
      {
        path: '/v1/clinics',
        respond: () =>
          jsonResponse(
            { data: [makeClinic({ name: 'Cedar Park Center' })] },
            {
              headers: {
                Link: '<https://api.crescendoaba.com/v1/clinics?cursor=0192b000-0000-7000-8000-000000000001>; rel="next"',
              },
            },
          ),
      },
    ])

    renderApp('/clinics')
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    sessionAlive = false
    await user.click(screen.getByRole('button', { name: /load more clinics/i }))

    expect(await screen.findByRole('heading', { name: 'Sign in' })).toBeInTheDocument()
    expect(
      screen.getByText(/signed out after a period of inactivity/i),
    ).toBeInTheDocument()
  })
})
