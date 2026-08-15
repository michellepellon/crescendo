// ABOUTME: Creating a clinic: idempotency key handling, capability gating, and kept input.
// ABOUTME: A retry after a server failure must not be able to create a second clinic.

import { describe, expect, it } from 'vitest'
import { screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  baseRoutes,
  jsonResponse,
  makeClinic,
  mockFetch,
  problemResponse,
  renderApp,
  VIEWER,
} from '../../test/helpers'

const VALIDATION_FAILURE = () =>
  problemResponse({
    type: 'https://api.crescendoaba.com/problems/validation-error',
    title: 'Your request is not valid.',
    status: 422,
    detail: '1 field failed validation.',
    errors: [{ pointer: '/name', detail: 'is required' }],
  })

const SERVER_FAILURE = () =>
  problemResponse({
    type: 'https://api.crescendoaba.com/problems/internal-error',
    title: 'Internal Server Error',
    status: 500,
  })

describe('creating a clinic', () => {
  it('creates the record and goes to it', async () => {
    const user = userEvent.setup()
    const created = makeClinic({ name: 'Georgetown Center', version: 1 })

    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        method: 'POST',
        path: '/v1/clinics',
        respond: () =>
          jsonResponse(created, {
            status: 201,
            headers: {
              ETag: '"1"',
              Location: `https://api.crescendoaba.com/v1/clinics/${created.id}`,
            },
          }),
      },
      {
        path: `/v1/clinics/${created.id}`,
        respond: () => jsonResponse(created, { headers: { ETag: '"1"' } }),
      },
    ])

    renderApp('/clinics/new')

    await user.type(await screen.findByLabelText(/clinic name/i), 'Georgetown Center')
    await user.type(screen.getByLabelText(/capacity/i), '36')
    await user.type(screen.getByLabelText(/^phone/i), '+15125550140')
    await user.click(screen.getByRole('button', { name: /create clinic/i }))

    const [post] = fetchMock.callsTo('/v1/clinics', 'POST')
    expect(post?.headers.get('Idempotency-Key')).toMatch(/^[0-9a-f-]{36}$/i)
    expect(post?.body).toMatchObject({
      name: 'Georgetown Center',
      capacity: 36,
      phone: '+15125550140',
      addr_country: 'US',
      hours: [],
    })

    expect(await screen.findByRole('heading', { name: 'Georgetown Center' })).toBeInTheDocument()
  })

  it('reuses the key when the server failed, so a retry cannot duplicate the clinic', async () => {
    const user = userEvent.setup()
    let attempts = 0

    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        method: 'POST',
        path: '/v1/clinics',
        respond: () => {
          attempts += 1
          return attempts === 1 ? SERVER_FAILURE() : SERVER_FAILURE()
        },
      },
    ])

    renderApp('/clinics/new')

    await user.type(await screen.findByLabelText(/clinic name/i), 'Georgetown Center')
    await user.click(screen.getByRole('button', { name: /create clinic/i }))
    await screen.findByText('Crescendo could not save this clinic')

    await user.click(screen.getByRole('button', { name: /create clinic/i }))
    await waitFor(() => expect(fetchMock.callsTo('/v1/clinics', 'POST')).toHaveLength(2))

    const posts = fetchMock.callsTo('/v1/clinics', 'POST')
    expect(posts[0]?.headers.get('Idempotency-Key')).toBe(posts[1]?.headers.get('Idempotency-Key'))
  })

  it('takes a fresh key once the server has rejected the body', async () => {
    const user = userEvent.setup()
    let attempts = 0

    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        method: 'POST',
        path: '/v1/clinics',
        respond: () => {
          attempts += 1
          return attempts === 1
            ? VALIDATION_FAILURE()
            : jsonResponse(makeClinic({ name: 'Georgetown Center' }), { status: 201 })
        },
      },
      { path: /\/v1\/clinics\/[0-9a-f-]+$/, respond: () => jsonResponse(makeClinic()) },
    ])

    renderApp('/clinics/new')

    await user.click(await screen.findByRole('button', { name: /create clinic/i }))

    const name = await screen.findByLabelText(/clinic name/i)
    await waitFor(() => expect(name).toHaveAttribute('aria-invalid', 'true'))

    await user.type(name, 'Georgetown Center')
    await user.click(screen.getByRole('button', { name: /create clinic/i }))
    await waitFor(() => expect(fetchMock.callsTo('/v1/clinics', 'POST')).toHaveLength(2))

    const posts = fetchMock.callsTo('/v1/clinics', 'POST')
    // A different body needs a different key: reusing one is what the server
    // answers 422 idempotency-key-reused for.
    expect(posts[0]?.headers.get('Idempotency-Key')).not.toBe(
      posts[1]?.headers.get('Idempotency-Key'),
    )
  })

  it('turns away an account without write access', async () => {
    mockFetch(baseRoutes(VIEWER))
    renderApp('/clinics/new')

    expect(await screen.findByText('Your account cannot add clinics')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /create clinic/i })).not.toBeInTheDocument()
  })
})

describe('a session that lapses mid-form', () => {
  it('keeps what was typed and gives it back after signing in again', async () => {
    const user = userEvent.setup()
    let sessionAlive = true

    const unauthenticated = () =>
      problemResponse({
        type: 'https://api.crescendoaba.com/problems/unauthenticated',
        title: 'Not signed in.',
        status: 401,
        detail: 'Those credentials are not valid.',
      })

    mockFetch([
      {
        path: '/v1/me',
        respond: () => (sessionAlive ? jsonResponse(ADMINISTRATOR) : unauthenticated()),
      },
      {
        method: 'POST',
        path: '/v1/auth/session',
        respond: () => {
          sessionAlive = true
          return jsonResponse(ADMINISTRATOR, { status: 201 })
        },
      },
      ...baseRoutes(ADMINISTRATOR).filter((route) => route.path !== '/v1/me'),
      { method: 'POST', path: '/v1/clinics', respond: unauthenticated },
    ])

    renderApp('/clinics/new')

    await user.type(await screen.findByLabelText(/clinic name/i), 'Georgetown Center')
    await user.type(screen.getByLabelText(/street address/i), '4402 Williams Drive')

    // The idle window lapses; the save is the request that finds out.
    sessionAlive = false
    await user.click(screen.getByRole('button', { name: /create clinic/i }))

    expect(await screen.findByRole('heading', { name: 'Sign in' })).toBeInTheDocument()
    expect(screen.getByText(/anything you had typed is still there/i)).toBeInTheDocument()

    await user.type(screen.getByLabelText(/work email/i), 'r.okafor@clinics.example')
    await user.type(screen.getByLabelText(/password/i), 'correct horse battery staple')
    await user.click(screen.getByRole('button', { name: /^sign in$/i }))

    // Back on the form, with the work still on it.
    expect(await screen.findByLabelText(/clinic name/i)).toHaveValue('Georgetown Center')
    expect(screen.getByLabelText(/street address/i)).toHaveValue('4402 Williams Drive')
  })
})
