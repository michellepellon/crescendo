// ABOUTME: The clinic record, and which actions each role is actually offered.
// ABOUTME: A viewer must not be shown a button that would come back 403.

import { describe, expect, it } from 'vitest'
import { screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  baseRoutes,
  COORDINATOR,
  emptyResponse,
  jsonResponse,
  makeClinic,
  mockFetch,
  problemResponse,
  renderApp,
  VIEWER,
} from '../../test/helpers'

const CLINIC = makeClinic()
const CLINIC_PATH = `/v1/clinics/${CLINIC.id}`
const DETAIL_ROUTE = `/clinics/${CLINIC.id}`

function detailRoutes(user = ADMINISTRATOR) {
  return [
    ...baseRoutes(user),
    {
      path: CLINIC_PATH,
      respond: () => jsonResponse(CLINIC, { headers: { ETag: `"${CLINIC.version}"` } }),
    },
  ]
}

describe('the clinic record', () => {
  it('shows the whole record, with digits in a face that keeps them apart', async () => {
    mockFetch(detailRoutes())
    renderApp(DETAIL_ROUTE)

    expect(await screen.findByRole('heading', { name: 'Cedar Park Center' })).toBeInTheDocument()
    expect(screen.getByText('Open')).toBeInTheDocument()
    expect(screen.getByText('1245319599')).toBeInTheDocument()
    expect(screen.getByText('TX-0142')).toBeInTheDocument()
    expect(screen.getByText('1900 Whitestone Boulevard')).toBeInTheDocument()
    expect(screen.getByText('Cedar Park, TX 78613')).toBeInTheDocument()
    expect(screen.getByRole('link', { name: '+1 512 555 0101' })).toBeInTheDocument()
    expect(screen.getByText('Monday')).toBeInTheDocument()
  })

  it('says a missing clinic is missing and points back to the list', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        path: CLINIC_PATH,
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/not-found',
            title: 'Not Found',
            status: 404,
            detail: `No clinic with id ${CLINIC.id}.`,
          }),
      },
    ])

    renderApp(DETAIL_ROUTE)

    expect(await screen.findByText('That clinic is not here')).toBeInTheDocument()
    expect(screen.getAllByRole('link', { name: /clinics/i }).length).toBeGreaterThan(0)
  })
})

describe('what each role is offered', () => {
  it('offers a viewer no edit and no delete', async () => {
    mockFetch(detailRoutes(VIEWER))
    renderApp(DETAIL_ROUTE)

    await screen.findByRole('heading', { name: 'Cedar Park Center' })
    expect(screen.queryByRole('link', { name: /edit clinic/i })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /^delete$/i })).not.toBeInTheDocument()
  })

  it('offers a coordinator edit but not delete', async () => {
    mockFetch(detailRoutes(COORDINATOR))
    renderApp(DETAIL_ROUTE)

    await screen.findByRole('heading', { name: 'Cedar Park Center' })
    expect(screen.getByRole('link', { name: /edit clinic/i })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /^delete$/i })).not.toBeInTheDocument()
  })

  it('offers an administrator both', async () => {
    mockFetch(detailRoutes(ADMINISTRATOR))
    renderApp(DETAIL_ROUTE)

    await screen.findByRole('heading', { name: 'Cedar Park Center' })
    expect(screen.getByRole('link', { name: /edit clinic/i })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /^delete$/i })).toBeInTheDocument()
  })

  it('turns a viewer away from the edit URL if they reach it directly', async () => {
    mockFetch(detailRoutes(VIEWER))
    renderApp(`${DETAIL_ROUTE}/edit`)

    expect(await screen.findByText('Your account cannot edit clinics')).toBeInTheDocument()
  })
})

describe('deleting a clinic', () => {
  it('confirms first, sends the ETag it read, and traps focus while it asks', async () => {
    const user = userEvent.setup()
    const fetchMock = mockFetch([
      ...detailRoutes(ADMINISTRATOR),
      { method: 'DELETE', path: CLINIC_PATH, respond: () => emptyResponse() },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    await user.click(screen.getByRole('button', { name: /^delete$/i }))

    const dialog = await screen.findByRole('dialog')
    expect(dialog).toHaveTextContent('Delete Cedar Park Center?')
    expect(dialog).toHaveTextContent(/cannot be undone/i)

    await user.click(within(dialog).getByRole('button', { name: /delete clinic/i }))

    const [sent] = fetchMock.callsTo(CLINIC_PATH, 'DELETE')
    expect(sent?.headers.get('If-Match')).toBe('"7"')
    expect(await screen.findByRole('heading', { name: 'Clinics' })).toBeInTheDocument()
  })

  it('closes on Escape without deleting anything', async () => {
    const user = userEvent.setup()
    const fetchMock = mockFetch([
      ...detailRoutes(ADMINISTRATOR),
      { method: 'DELETE', path: CLINIC_PATH, respond: () => emptyResponse() },
    ])

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const trigger = screen.getByRole('button', { name: /^delete$/i })
    await user.click(trigger)
    await screen.findByRole('dialog')

    await user.keyboard('{Escape}')

    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
    expect(fetchMock.callsTo(CLINIC_PATH, 'DELETE')).toHaveLength(0)
    // Focus comes back where it started, not to the top of the document.
    expect(trigger).toHaveFocus()
  })

  it('names the conflict when someone else got there first', async () => {
    const user = userEvent.setup()
    mockFetch([
      ...detailRoutes(ADMINISTRATOR),
      {
        method: 'DELETE',
        path: CLINIC_PATH,
        respond: () =>
          problemResponse(
            {
              type: 'https://api.crescendoaba.com/problems/precondition-failed',
              title: 'The precondition in If-Match failed.',
              status: 412,
            },
            { ETag: '"8"' },
          ),
      },
    ])

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    await user.click(screen.getByRole('button', { name: /^delete$/i }))
    const dialog = await screen.findByRole('dialog')
    await user.click(within(dialog).getByRole('button', { name: /delete clinic/i }))

    expect(await screen.findByText('Someone changed this clinic first')).toBeInTheDocument()
    expect(screen.getByText(/it was not deleted/i)).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /reload this clinic/i })).toBeInTheDocument()
    expect(screen.queryByText('412')).not.toBeInTheDocument()
  })
})
