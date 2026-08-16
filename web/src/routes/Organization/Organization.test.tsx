// ABOUTME: The organization screen: the whole tree, the level columns, and what a viewer is offered.
// ABOUTME: Depth is asserted as a column position, because that is what the design claims it is.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  GULF_COAST_ID,
  MOUNTAIN_WEST_ID,
  ORG_UNITS,
  ROOT_ID,
  VIEWER,
  baseRoutes,
  jsonResponse,
  makeOrgUnit,
  mockFetch,
  orgRoutes,
  problemResponse,
  renderApp,
} from '../../test/helpers'

/** Which cell of its row a unit's name sits in. The column is the level. */
function columnOf(name: string): number {
  const cell = screen.getByRole('rowheader', { name: new RegExp(`^${name}`) })
  const row = cell.closest('tr')
  if (!row) throw new Error(`${name} is not in a row`)
  return [...(row as HTMLTableRowElement).cells].indexOf(cell as HTMLTableCellElement)
}

describe('the tree', () => {
  it('draws every unit and puts each one in the column for its own level', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization')

    await screen.findByRole('rowheader', { name: /^Crescendo/ })

    // The columns are headed from the reference data, not from anything typed
    // into the component.
    const table = screen.getByRole('table')
    const headers = within(table)
      .getAllByRole('columnheader')
      .map((header) => header.textContent)
    expect(headers).toEqual(['Organization', 'Area', 'Market', 'Units below', 'Last changed'])

    // Depth is a column position, which is the whole claim the design makes.
    expect(columnOf('Crescendo')).toBe(0)
    expect(columnOf('Gulf Coast')).toBe(1)
    expect(columnOf('Mountain West')).toBe(1)
    expect(columnOf('Houston')).toBe(2)
    expect(columnOf('Denver')).toBe(2)

    // Tree order is the server's, so a unit always follows the one it is in.
    const names = within(table)
      .getAllByRole('rowheader')
      .map((cell) => cell.textContent?.replace(/,.*$/, ''))
    expect(names).toEqual([
      'Crescendo',
      'Gulf Coast',
      'Houston',
      'New Orleans',
      'Mountain West',
      'Denver',
    ])
  })

  it('counts what sits below each unit and says so in words for a leaf', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization')

    const root = (await screen.findByRole('rowheader', { name: /^Crescendo/ })).closest('tr')
    expect(within(root as HTMLElement).getByText('5')).toBeInTheDocument()

    const area = screen.getByRole('rowheader', { name: /^Gulf Coast/ }).closest('tr')
    expect(within(area as HTMLElement).getByText('2')).toBeInTheDocument()

    // A market holds no units, and "None" is a word rather than a zero, because
    // a zero in a column of counts reads as a measurement that came out empty.
    const market = screen.getByRole('rowheader', { name: /^Denver/ }).closest('tr')
    expect(within(market as HTMLElement).getByText('None')).toBeInTheDocument()
  })

  it('names each unit parent in text, since adjacency is only a visual signal', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization')

    expect(await screen.findByRole('rowheader', { name: /Houston, inside Gulf Coast/ })).toBeInTheDocument()
    expect(screen.getByRole('rowheader', { name: /Denver, inside Mountain West/ })).toBeInTheDocument()
  })

  it('asks the server for retired units rather than hiding them here', async () => {
    const retired = [
      ...ORG_UNITS,
      makeOrgUnit({
        id: '0192c000-0000-7000-8000-00000000000f',
        name: 'Rio Grande',
        code: 'RGV',
        parent_id: GULF_COAST_ID,
        path: `/${ROOT_ID}/${GULF_COAST_ID}/0192c000-0000-7000-8000-00000000000f/`,
        retired_at: '2026-07-30T10:00:00Z',
      }),
    ]

    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/org-unit-types', respond: () => jsonResponse({ data: [] }) },
      {
        path: '/v1/org-units',
        respond: (call) =>
          jsonResponse({ data: call.url.includes('include_retired=true') ? retired : ORG_UNITS }),
      },
    ])

    const user = userEvent.setup()
    renderApp('/organization')

    await screen.findByRole('rowheader', { name: /^Crescendo/ })
    expect(screen.queryByText('Rio Grande')).not.toBeInTheDocument()

    await user.click(screen.getByRole('checkbox', { name: /include retired units/i }))

    expect(await screen.findByText('Rio Grande')).toBeInTheDocument()
    expect(fetchMock.callsTo(/include_retired=true/).length).toBeGreaterThan(0)
    // Retirement carries the word, not only a tint.
    expect(screen.getByText('Retired')).toBeInTheDocument()
  })

  it('says how to populate the tree when there is nothing in it', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes([])])

    renderApp('/organization')

    expect(await screen.findByText('No units yet')).toBeInTheDocument()
    expect(screen.getByText(/add the top-level unit first/i)).toBeInTheDocument()
  })

  it('explains a failed load without showing a status code', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/org-unit-types', respond: () => jsonResponse({ data: [] }) },
      {
        path: '/v1/org-units',
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/internal-error',
            title: 'Internal Server Error',
            status: 500,
          }),
      },
    ])

    renderApp('/organization')

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/the organization could not be loaded/i)
    expect(alert).toHaveTextContent(/the failure has been logged/i)
    expect(alert).not.toHaveTextContent('500')
  })
})

describe('what an account without manage access is offered', () => {
  it('hides every write affordance from a viewer', async () => {
    mockFetch([...baseRoutes(VIEWER), ...orgRoutes()])

    renderApp('/organization')

    await screen.findByRole('rowheader', { name: /^Crescendo/ })
    expect(screen.queryByRole('link', { name: /new unit/i })).not.toBeInTheDocument()
  })

  it('hides the write affordances on a unit too', async () => {
    const gulfCoast = ORG_UNITS.find((unit) => unit.id === GULF_COAST_ID)
    mockFetch([
      ...baseRoutes(VIEWER),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${GULF_COAST_ID}`,
        respond: () => jsonResponse(gulfCoast, { headers: { ETag: '"2"' } }),
      },
      { path: `/v1/org-units/${GULF_COAST_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(`/organization/${GULF_COAST_ID}`)

    await screen.findByRole('heading', { name: 'Gulf Coast' })
    expect(screen.queryByRole('button', { name: /^move$/i })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /^retire$/i })).not.toBeInTheDocument()
    expect(screen.queryByRole('link', { name: /^rename$/i })).not.toBeInTheDocument()
    expect(screen.queryByRole('link', { name: /add inside this/i })).not.toBeInTheDocument()
  })

  it('refuses the section outright when the account cannot read it at all', async () => {
    const stranger = { ...VIEWER, capabilities: { ...VIEWER.capabilities, can_read_org_units: false } }
    mockFetch([...baseRoutes(stranger)])

    renderApp('/organization')

    expect(await screen.findByText(/your account cannot see the organization/i)).toBeInTheDocument()
    // And the section is not advertised in the navigation either.
    await waitFor(() =>
      expect(screen.queryByRole('link', { name: 'Organization' })).not.toBeInTheDocument(),
    )
  })

  it('puts the section in the navigation for an account that can read it', async () => {
    mockFetch([...baseRoutes(VIEWER), ...orgRoutes()])

    renderApp('/organization')

    await screen.findByRole('rowheader', { name: /^Crescendo/ })
    expect(screen.getByRole('link', { name: 'Organization' })).toHaveAttribute(
      'aria-current',
      'page',
    )
  })
})

describe('the level reference data', () => {
  it('heads the columns from the reference data and never from a hardcoded name', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        path: '/v1/org-unit-types',
        respond: () =>
          jsonResponse({
            data: [
              {
                code: 'organization',
                label: 'Enterprise',
                description: null,
                display_order: 10,
                depth: 0,
                is_root: true,
                requires_parent: false,
                can_contain_units: true,
                can_contain_clinics: false,
                allows_leader: true,
                counts_toward_rollup: true,
                is_scope_assignable: true,
                retired_at: null,
              },
              {
                code: 'area',
                label: 'Division',
                description: null,
                display_order: 20,
                depth: 1,
                is_root: false,
                requires_parent: true,
                can_contain_units: true,
                can_contain_clinics: false,
                allows_leader: true,
                counts_toward_rollup: true,
                is_scope_assignable: true,
                retired_at: null,
              },
              {
                code: 'market',
                label: 'Territory',
                description: null,
                display_order: 30,
                depth: 2,
                is_root: false,
                requires_parent: true,
                can_contain_units: false,
                can_contain_clinics: true,
                allows_leader: true,
                counts_toward_rollup: true,
                is_scope_assignable: true,
                retired_at: null,
              },
            ],
          }),
      },
      { path: '/v1/org-units', respond: () => jsonResponse({ data: ORG_UNITS }) },
    ])

    renderApp('/organization')

    await screen.findByRole('rowheader', { name: /^Crescendo/ })
    const headers = within(screen.getByRole('table'))
      .getAllByRole('columnheader')
      .map((header) => header.textContent)
    expect(headers.slice(0, 3)).toEqual(['Enterprise', 'Division', 'Territory'])
    expect(screen.queryByText('Market')).not.toBeInTheDocument()
  })
})

describe('navigating into a unit', () => {
  it('opens the unit from its name in the tree', async () => {
    const mountainWest = ORG_UNITS.find((unit) => unit.id === MOUNTAIN_WEST_ID)
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${MOUNTAIN_WEST_ID}`,
        respond: () => jsonResponse(mountainWest, { headers: { ETag: '"1"' } }),
      },
      {
        path: `/v1/org-units/${MOUNTAIN_WEST_ID}/placements`,
        respond: () => jsonResponse({ data: [] }),
      },
    ])
    const user = userEvent.setup()

    renderApp('/organization')

    await user.click(await screen.findByRole('link', { name: 'Mountain West' }))
    expect(await screen.findByRole('heading', { name: 'Mountain West' })).toBeInTheDocument()
  })
})
