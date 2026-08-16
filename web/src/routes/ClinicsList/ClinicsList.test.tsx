// ABOUTME: The clinics list: rows, the empty and error states, and following the next link.
// ABOUTME: Status labels must come from reference data, never from a constant in the app.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  baseRoutes,
  currentLocation,
  DENVER_ID,
  GULF_COAST_ID,
  HOUSTON_ID,
  jsonResponse,
  makeClinic,
  mockFetch,
  orgRoutes,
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
      ...orgRoutes(),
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
      ...orgRoutes(),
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
      ...orgRoutes(),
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
      ...orgRoutes(),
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
      ...orgRoutes(),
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
      ...orgRoutes(),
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
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])

    renderApp('/clinics')

    await screen.findByRole('link', { name: 'Cedar Park Center' })
    expect(screen.queryByRole('link', { name: /new clinic/i })).not.toBeInTheDocument()
  })

  it('offers the empty state that fits a read-only account', async () => {
    mockFetch([
      ...baseRoutes(VIEWER),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp('/clinics')

    expect(await screen.findByText('No clinics yet')).toBeInTheDocument()
    expect(screen.getByText(/added by your administrators will appear here/i)).toBeInTheDocument()
    expect(screen.queryByRole('link', { name: /new clinic/i })).not.toBeInTheDocument()
  })
})

/*
 * Filtering by a unit is a server-side subtree query, not a hidden row. An area
 * holds no clinics directly, so anything that filtered on the direct children
 * would show an empty table for every area in the organization.
 */
describe('filtering by part of the organization', () => {
  it('sends the unit as a query parameter and puts it in the address bar', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])
    const user = userEvent.setup()

    renderApp('/clinics')
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    const filter = screen.getByRole('combobox', { name: /filter by part of the organization/i })
    await user.click(filter)
    await user.click(await screen.findByRole('option', { name: /Gulf Coast/ }))

    await waitFor(() =>
      expect(fetchMock.callsTo(new RegExp(`org_unit=${GULF_COAST_ID}`)).length).toBeGreaterThan(0),
    )
    // Linkable and back-buttonable: the filter lives in the URL, not in a ref.
    expect(currentLocation()).toContain(`org_unit=${GULF_COAST_ID}`)
  })

  it('applies a unit taken straight from the URL, so a filtered list can be shared', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])

    renderApp(`/clinics?org_unit=${HOUSTON_ID}`)

    await screen.findByRole('link', { name: 'Cedar Park Center' })
    expect(fetchMock.callsTo(new RegExp(`org_unit=${HOUSTON_ID}`)).length).toBeGreaterThan(0)
    // The name, not the id: an id in a sentence tells a coordinator nothing.
    expect(screen.getByText(/1 clinic in Houston\./i)).toBeInTheDocument()
  })

  it('composes with the status filter rather than replacing it', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])
    const user = userEvent.setup()

    renderApp(`/clinics?status=open`)
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    await user.click(screen.getByRole('combobox', { name: /filter by part of the organization/i }))
    await user.click(await screen.findByRole('option', { name: /Denver/ }))

    await waitFor(() => {
      const both = fetchMock.callsTo(/status=open/).filter((call) => call.url.includes('org_unit='))
      expect(both.length).toBeGreaterThan(0)
    })
    expect(currentLocation()).toContain('status=open')
    expect(currentLocation()).toContain(`org_unit=${DENVER_ID}`)
  })

  it('keeps the filter on the next page, because the link the server sent carries it', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: /cursor=/,
        respond: () => jsonResponse({ data: [ROUND_ROCK] }),
      },
      {
        path: '/v1/clinics',
        respond: () =>
          jsonResponse(
            { data: [CEDAR_PARK] },
            {
              headers: {
                Link: `<https://api.crescendoaba.com/v1/clinics?org_unit=${GULF_COAST_ID}>; rel="self", <https://api.crescendoaba.com/v1/clinics?org_unit=${GULF_COAST_ID}&cursor=0192b000-0000-7000-8000-000000000001>; rel="next"`,
              },
            },
          ),
      },
    ])
    const user = userEvent.setup()

    renderApp(`/clinics?org_unit=${GULF_COAST_ID}`)
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    await user.click(screen.getByRole('button', { name: /load more clinics/i }))

    expect(await screen.findByRole('link', { name: 'Round Rock Center' })).toBeInTheDocument()
    // Followed verbatim from the Link header, reduced to this origin.
    expect(fetchMock.callsTo(/cursor=/)[0]?.url).toBe(
      `/v1/clinics?org_unit=${GULF_COAST_ID}&cursor=0192b000-0000-7000-8000-000000000001`,
    )
  })

  it('names the unit in the empty state and offers a way back out of it', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])
    const user = userEvent.setup()

    renderApp(`/clinics?org_unit=${DENVER_ID}`)

    expect(await screen.findByText('No clinics in Denver')).toBeInTheDocument()

    await user.click(screen.getByRole('button', { name: /show all clinics/i }))

    expect(currentLocation()).not.toContain('org_unit')
  })

  it('clears both filters at once, because one of them left behind is a surprise', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])
    const user = userEvent.setup()

    renderApp(`/clinics?status=open&org_unit=${GULF_COAST_ID}`)
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    await user.click(screen.getByRole('button', { name: /clear filter/i }))

    expect(currentLocation()).toBe('/clinics')
  })

  it('offers the root and both levels beneath it, each said to be what it is', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])
    const user = userEvent.setup()

    renderApp('/clinics')
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    await user.click(screen.getByRole('combobox', { name: /filter by part of the organization/i }))
    const listbox = await screen.findByRole('listbox')
    const options = within(listbox)
      .getAllByRole('option')
      .map((option) => option.textContent ?? '')

    // Everywhere, then the tree in the order the server returned it.
    expect(options[0]).toMatch(/everywhere/i)
    expect(options).toHaveLength(7)
    // The level comes from the reference data, next to the name that needs it.
    expect(options.find((text) => text.startsWith('Gulf Coast'))).toMatch(/Area/)
    expect(options.find((text) => text.startsWith('Houston'))).toMatch(/Market/)
  })

  it('leaves the filter out entirely when the organization could not be read', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/org-unit-types', respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/org-units', respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [CEDAR_PARK] }) },
    ])

    renderApp('/clinics')
    await screen.findByRole('link', { name: 'Cedar Park Center' })

    // An empty picker is worse than none: it offers a choice that cannot be made.
    expect(
      screen.queryByRole('combobox', { name: /filter by part of the organization/i }),
    ).not.toBeInTheDocument()
    expect(screen.getByRole('combobox', { name: /filter by status/i })).toBeInTheDocument()
  })
})
