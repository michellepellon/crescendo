// ABOUTME: Adding a unit: the level derived from the parent, validation, and the idempotency key.
// ABOUTME: The key is asserted on both attempts, because that is what stops a retry doubling the tree.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  GULF_COAST_ID,
  ORG_UNITS,
  ORG_UNIT_TYPES,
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
import type { Route } from '../../test/helpers'

const CREATED_ID = '0192c000-0000-7000-8000-0000000000c1'

function created() {
  return makeOrgUnit({
    id: CREATED_ID,
    name: 'Austin',
    code: 'AUS',
    parent_id: GULF_COAST_ID,
    path: `/${ROOT_ID}/${GULF_COAST_ID}/${CREATED_ID}/`,
    version: 1,
  })
}

/** Chooses a parent from the Radix select with the keyboard, as a user would. */
async function chooseParent(user: ReturnType<typeof userEvent.setup>, name: RegExp) {
  const field = screen.getByRole('combobox', { name: /goes inside/i })
  await waitFor(() => {
    field.focus()
    expect(field).toHaveFocus()
  })
  await user.keyboard('{ArrowDown}')
  await user.click(await screen.findByRole('option', { name }))
}

function newRoutes(extra: Route[] = []): Route[] {
  return [...baseRoutes(ADMINISTRATOR), ...orgRoutes(), ...extra]
}

describe('choosing where the unit goes', () => {
  it('derives the level from the parent instead of asking for it twice', async () => {
    mockFetch(newRoutes())
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)

    // Nothing chosen yet, so the level is a question mark rather than a guess.
    expect(screen.getByText(/choose where the unit goes and its level appears here/i)).toBeInTheDocument()

    await chooseParent(user, /^Gulf Coast/)

    // A market is the only level that can sit under an area, so it is stated
    // rather than offered as a second choice to get wrong.
    await waitFor(() => expect(screen.getByText('Market')).toBeInTheDocument())
    expect(screen.getByText(/clinics hang directly off a market/i)).toBeInTheDocument()
    expect(screen.queryByRole('combobox', { name: /^level/i })).not.toBeInTheDocument()
  })

  it('offers only units that can hold something inside them', async () => {
    mockFetch(newRoutes())
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    const field = screen.getByRole('combobox', { name: /goes inside/i })
    await waitFor(() => {
      field.focus()
      expect(field).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')

    const listbox = await screen.findByRole('listbox')
    const options = within(listbox)
      .getAllByRole('option')
      .map((option) => option.textContent ?? '')
    expect(options).toHaveLength(3)
    expect(options.some((option) => option.includes('Houston'))).toBe(false)
  })

  it('preselects the parent when arriving from a unit', async () => {
    mockFetch(newRoutes())

    renderApp(`/organization/new?parent=${GULF_COAST_ID}`)

    await screen.findByLabelText(/name \(required\)/i)
    expect(screen.getByRole('combobox', { name: /goes inside/i })).toHaveTextContent('Gulf Coast')
    expect(screen.getByText('Market')).toBeInTheDocument()
  })

  it('asks for the level when more than one could sit in the same place', async () => {
    const ambiguous = [
      ...ORG_UNIT_TYPES,
      {
        code: 'region',
        label: 'Region',
        description: 'An alternative to an area for the states that report separately.',
        display_order: 25,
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
    ]

    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes(ORG_UNITS, ambiguous)])
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    await chooseParent(user, /^Crescendo/)

    const level = await screen.findByRole('combobox', { name: /level \(required\)/i })
    await waitFor(() => {
      level.focus()
      expect(level).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')

    const listbox = await screen.findByRole('listbox')
    const options = within(listbox)
      .getAllByRole('option')
      .map((option) => option.textContent ?? '')
    expect(options.some((option) => option.startsWith('Area'))).toBe(true)
    expect(options.some((option) => option.startsWith('Region'))).toBe(true)
    // A market cannot sit under the organization, so it is not among them.
    expect(options.some((option) => option.startsWith('Market'))).toBe(false)
  })
})

describe('sending the create', () => {
  it('carries an idempotency key and goes to the unit it made', async () => {
    const fetchMock = mockFetch(
      newRoutes([
        {
          method: 'POST',
          path: '/v1/org-units',
          respond: () => jsonResponse(created(), { status: 201, headers: { ETag: '"1"' } }),
        },
        {
          path: `/v1/org-units/${CREATED_ID}`,
          respond: () => jsonResponse(created(), { headers: { ETag: '"1"' } }),
        },
        { path: `/v1/org-units/${CREATED_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      ]),
    )
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    await chooseParent(user, /^Gulf Coast/)
    await user.type(screen.getByLabelText(/name \(required\)/i), 'Austin')
    await user.type(screen.getByLabelText(/code/i), 'AUS')
    await user.click(screen.getByRole('button', { name: /add unit/i }))

    await waitFor(() => expect(fetchMock.callsTo('/v1/org-units', 'POST')).toHaveLength(1))
    const call = fetchMock.callsTo('/v1/org-units', 'POST')[0]
    expect(call?.headers.get('Idempotency-Key')).toMatch(/^[0-9a-f-]{36}$/i)
    expect(call?.body).toEqual({
      unit_type: 'market',
      name: 'Austin',
      code: 'AUS',
      parent_id: GULF_COAST_ID,
    })

    expect(await screen.findByRole('heading', { name: 'Austin' })).toBeInTheDocument()
  })

  it('reuses the key when the server never answered, so a retry cannot double up', async () => {
    let attempts = 0
    const fetchMock = mockFetch(
      newRoutes([
        {
          method: 'POST',
          path: '/v1/org-units',
          respond: () => {
            attempts += 1
            if (attempts === 1) throw new TypeError('Failed to fetch')
            return jsonResponse(created(), { status: 201, headers: { ETag: '"1"' } })
          },
        },
        {
          path: `/v1/org-units/${CREATED_ID}`,
          respond: () => jsonResponse(created(), { headers: { ETag: '"1"' } }),
        },
        { path: `/v1/org-units/${CREATED_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      ]),
    )
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    await chooseParent(user, /^Gulf Coast/)
    await user.type(screen.getByLabelText(/name \(required\)/i), 'Austin')

    await user.click(screen.getByRole('button', { name: /add unit/i }))
    expect(await screen.findByRole('alert')).toHaveTextContent(/could not be reached/i)

    await user.click(screen.getByRole('button', { name: /add unit/i }))

    await waitFor(() => expect(fetchMock.callsTo('/v1/org-units', 'POST')).toHaveLength(2))
    const [first, second] = fetchMock.callsTo('/v1/org-units', 'POST')
    expect(second?.headers.get('Idempotency-Key')).toBe(first?.headers.get('Idempotency-Key'))
  })

  it('takes a fresh key once the server has read the body and refused it', async () => {
    const fetchMock = mockFetch(
      newRoutes([
        {
          method: 'POST',
          path: '/v1/org-units',
          respond: () =>
            problemResponse({
              type: 'https://api.crescendoaba.com/problems/validation-error',
              title: 'Your request is not valid.',
              status: 422,
              detail: '1 field failed validation.',
              errors: [
                { pointer: '/name', detail: 'must be 1 to 200 characters after trimming whitespace' },
              ],
            }),
        },
      ]),
    )
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    await chooseParent(user, /^Gulf Coast/)
    const name = screen.getByLabelText(/name \(required\)/i)
    await user.type(name, 'Austin  ')

    await user.click(screen.getByRole('button', { name: /add unit/i }))

    // The server's message lands on the field it came from, not in a banner.
    await waitFor(() => expect(name).toHaveAccessibleDescription(/1 to 200 characters/i))
    expect(name).toHaveAttribute('aria-invalid', 'true')

    await user.clear(name)
    await user.type(name, 'Austin')
    await user.click(screen.getByRole('button', { name: /add unit/i }))

    await waitFor(() => expect(fetchMock.callsTo('/v1/org-units', 'POST')).toHaveLength(2))
    const [first, second] = fetchMock.callsTo('/v1/org-units', 'POST')
    expect(second?.headers.get('Idempotency-Key')).not.toBe(first?.headers.get('Idempotency-Key'))
  })

  it('names what is missing rather than greying the button out', async () => {
    const fetchMock = mockFetch(newRoutes())
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    await user.click(screen.getByRole('button', { name: /add unit/i }))

    // Nothing was sent, and both missing answers say so on their own field.
    expect(fetchMock.callsTo('/v1/org-units', 'POST')).toHaveLength(0)
    const parent = screen.getByRole('combobox', { name: /goes inside/i })
    await waitFor(() => expect(parent).toHaveAccessibleDescription(/choose where this unit sits/i))
    expect(parent).toHaveAttribute('aria-invalid', 'true')

    const name = screen.getByLabelText(/name \(required\)/i)
    expect(name).toHaveAccessibleDescription(/give this unit a name/i)
    expect(name).toHaveAttribute('aria-invalid', 'true')

    // A name of nothing but spaces is still no name.
    await chooseParent(user, /^Gulf Coast/)
    await user.type(name, '   ')
    await user.click(screen.getByRole('button', { name: /add unit/i }))
    expect(fetchMock.callsTo('/v1/org-units', 'POST')).toHaveLength(0)
    await waitFor(() => expect(name).toHaveAccessibleDescription(/give this unit a name/i))
  })

  it('puts a server message about the parent onto the parent field', async () => {
    mockFetch(
      newRoutes([
        {
          method: 'POST',
          path: '/v1/org-units',
          respond: () =>
            problemResponse({
              type: 'https://api.crescendoaba.com/problems/validation-error',
              title: 'Your request is not valid.',
              status: 422,
              detail: '1 field failed validation.',
              errors: [
                {
                  pointer: '/parent_id',
                  detail: 'a market sits at depth 2, so its parent must be at 1, but this one is at 0',
                },
              ],
            }),
        },
      ]),
    )
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    await chooseParent(user, /^Gulf Coast/)
    await user.type(screen.getByLabelText(/name \(required\)/i), 'Austin')
    await user.click(screen.getByRole('button', { name: /add unit/i }))

    const parent = await screen.findByRole('combobox', { name: /goes inside/i })
    await waitFor(() => expect(parent).toHaveAccessibleDescription(/a market sits at depth 2/i))
  })
})

describe('the first unit of all', () => {
  it('offers the root level with no parent when nothing exists yet', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes([]),
      {
        method: 'POST',
        path: '/v1/org-units',
        respond: () =>
          jsonResponse(
            makeOrgUnit({
              id: ROOT_ID,
              unit_type: 'organization',
              name: 'Crescendo',
              code: null,
              parent_id: null,
              path: `/${ROOT_ID}/`,
              depth: 0,
              is_root: true,
              version: 1,
            }),
            { status: 201, headers: { ETag: '"1"' } },
          ),
      },
      {
        path: `/v1/org-units/${ROOT_ID}`,
        respond: () =>
          jsonResponse(
            makeOrgUnit({
              id: ROOT_ID,
              unit_type: 'organization',
              name: 'Crescendo',
              code: null,
              parent_id: null,
              path: `/${ROOT_ID}/`,
              depth: 0,
              is_root: true,
              version: 1,
            }),
            { headers: { ETag: '"1"' } },
          ),
      },
      { path: `/v1/org-units/${ROOT_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
    ])
    const user = userEvent.setup()

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)
    expect(screen.queryByRole('combobox', { name: /goes inside/i })).not.toBeInTheDocument()
    // Scoped to the form: "Organization" is also the name of the section in the
    // navigation, and this assertion is about the derived level.
    const form = screen.getByRole('button', { name: /add unit/i }).closest('form')
    expect(within(form as HTMLElement).getByText('Organization')).toBeInTheDocument()

    await user.type(screen.getByLabelText(/name \(required\)/i), 'Crescendo')
    await user.click(screen.getByRole('button', { name: /add unit/i }))

    await waitFor(() => expect(fetchMock.callsTo('/v1/org-units', 'POST')).toHaveLength(1))
    expect(fetchMock.callsTo('/v1/org-units', 'POST')[0]?.body).toEqual({
      unit_type: 'organization',
      name: 'Crescendo',
      code: null,
      parent_id: null,
    })
  })
})

describe('an account that cannot change the organization', () => {
  it('is told so instead of being shown a form that would be refused', async () => {
    mockFetch([...baseRoutes(VIEWER), ...orgRoutes()])

    renderApp('/organization/new')

    expect(
      await screen.findByText(/your account cannot add organization units/i),
    ).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /add unit/i })).not.toBeInTheDocument()
  })
})
