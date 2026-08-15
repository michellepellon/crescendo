// ABOUTME: The clinics list: rows, the empty and error states, and following the next link.
// ABOUTME: Status labels must come from reference data, never from a constant in the app.

import { describe, expect, it } from 'vitest'
import { screen, within } from '@testing-library/react'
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

const CEDAR_PARK = makeClinic({
  id: '0192b000-0000-7000-8000-000000000001',
  name: 'Cedar Park Center',
  status: 'open',
  addr_locality: 'Cedar Park',
  addr_region: 'TX',
  capacity: 48,
  phone: '+15125550101',
})

const ROUND_ROCK = makeClinic({
  id: '0192b000-0000-7000-8000-000000000002',
  name: 'Round Rock Center',
  status: 'temporarily_closed',
  addr_locality: 'Round Rock',
  addr_region: 'TX',
  capacity: 32,
  phone: '+15125550188',
})

describe('the clinics list', () => {
  it('shows each clinic with the details a coordinator scans for', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK, ROUND_ROCK] }) },
    ])

    renderApp('/clinics')

    const row = (await screen.findByRole('link', { name: 'Cedar Park Center' })).closest('tr')
    expect(row).not.toBeNull()

    const cells = within(row as HTMLElement)
    expect(cells.getByText('Open')).toBeInTheDocument()
    expect(cells.getByText('Cedar Park, TX')).toBeInTheDocument()
    expect(cells.getByText('48')).toBeInTheDocument()
    expect(cells.getByRole('link', { name: '+1 512 555 0101' })).toHaveAttribute(
      'href',
      'tel:+15125550101',
    )

    // The label comes from /v1/clinic-statuses, not from a lookup table in the app.
    expect(screen.getByText('Temporarily Closed')).toBeInTheDocument()
  })

  it('says how to populate the list when there is nothing in it', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp('/clinics')

    expect(await screen.findByText('No clinics yet')).toBeInTheDocument()
    expect(
      screen.getByText(/add the first clinic and it will appear here/i),
    ).toBeInTheDocument()
  })

  it('explains a failed load and offers to try again', async () => {
    let attempts = 0

    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        path: '/v1/clinics',
        respond: () => {
          attempts += 1
          return attempts === 1
            ? problemResponse({
                type: 'https://api.crescendoaba.com/problems/internal-error',
                title: 'Internal Server Error',
                status: 500,
              })
            : jsonResponse({ data: [CEDAR_PARK] })
        },
      },
    ])

    const user = userEvent.setup()
    renderApp('/clinics')

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('The clinic list could not be loaded')
    expect(alert).toHaveTextContent(/try again in a moment/i)

    await user.click(screen.getByRole('button', { name: /try again/i }))

    expect(await screen.findByRole('link', { name: 'Cedar Park Center' })).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('follows the next link and appends the page it gets back', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        path: /\/v1\/clinics\?cursor=/,
        respond: () => jsonResponse({ data: [ROUND_ROCK] }),
      },
      {
        path: '/v1/clinics',
        respond: () =>
          jsonResponse(
            { data: [CEDAR_PARK] },
            {
              headers: {
                Link: '<https://api.crescendoaba.com/v1/clinics>; rel="self", <https://api.crescendoaba.com/v1/clinics?cursor=0192b000-0000-7000-8000-000000000001>; rel="next"',
              },
            },
          ),
      },
    ])

    const user = userEvent.setup()
    renderApp('/clinics')

    await screen.findByRole('link', { name: 'Cedar Park Center' })
    expect(screen.queryByRole('link', { name: 'Round Rock Center' })).not.toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /load more clinics/i }))

    expect(await screen.findByRole('link', { name: 'Round Rock Center' })).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Cedar Park Center' })).toBeInTheDocument()

    // The API's own host is rewritten to this origin, so the cookie still travels.
    const followed = fetchMock.callsTo(/cursor=/)[0]
    expect(followed?.url).toBe('/v1/clinics?cursor=0192b000-0000-7000-8000-000000000001')

    // Nothing left to fetch, so the control goes away rather than lying.
    expect(screen.queryByRole('button', { name: /load more clinics/i })).not.toBeInTheDocument()
  })

  it('sorts on a column heading and says so to assistive technology', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK, ROUND_ROCK] }) },
    ])

    const user = userEvent.setup()
    renderApp('/clinics')

    await screen.findByRole('link', { name: 'Cedar Park Center' })

    const capacityHeader = screen.getByRole('columnheader', { name: /capacity/i })
    expect(capacityHeader).toHaveAttribute('aria-sort', 'none')

    await user.click(within(capacityHeader).getByRole('button'))
    expect(capacityHeader).toHaveAttribute('aria-sort', 'ascending')

    const names = screen.getAllByRole('rowheader').map((cell) => cell.textContent)
    expect(names[0]).toContain('Round Rock Center')

    await user.click(within(capacityHeader).getByRole('button'))
    expect(capacityHeader).toHaveAttribute('aria-sort', 'descending')
    expect(screen.getAllByRole('rowheader')[0]?.textContent).toContain('Cedar Park Center')
  })

  it('shows an unknown status code rather than inventing a label for it', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        path: '/v1/clinics',
        respond: () => jsonResponse({ data: [makeClinic({ status: 'relocating' })] }),
      },
    ])

    renderApp('/clinics')

    expect(await screen.findByText('relocating')).toBeInTheDocument()
  })
})

describe('what a viewer is offered', () => {
  it('does not show write affordances that would be refused', async () => {
    mockFetch([
      ...baseRoutes(VIEWER),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])

    renderApp('/clinics')

    await screen.findByRole('link', { name: 'Cedar Park Center' })
    expect(screen.queryByRole('link', { name: /new clinic/i })).not.toBeInTheDocument()
  })

  it('offers the empty state that fits a read-only account', async () => {
    mockFetch([
      ...baseRoutes(VIEWER),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp('/clinics')

    expect(await screen.findByText('No clinics yet')).toBeInTheDocument()
    expect(screen.getByText(/added by your administrators will appear here/i)).toBeInTheDocument()
    expect(screen.queryByRole('link', { name: /new clinic/i })).not.toBeInTheDocument()
  })
})
