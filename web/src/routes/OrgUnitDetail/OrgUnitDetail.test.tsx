// ABOUTME: One unit: its trail, what it holds, moving it, retiring it and its placement history.
// ABOUTME: Both writes are asserted to carry If-Match, because that is what stops a silent overwrite.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  DENVER_ID,
  GULF_COAST_ID,
  HOUSTON_ID,
  MOUNTAIN_WEST_ID,
  NEW_ORLEANS_ID,
  ORG_UNITS,
  ROOT_ID,
  baseRoutes,
  emptyResponse,
  jsonResponse,
  makeClinic,
  makeOrgUnit,
  makePlacement,
  mockFetch,
  orgRoutes,
  problemResponse,
  renderApp,
} from '../../test/helpers'
import type { Clinic, OrgUnit, Placement } from '../../lib/types'
import type { Route } from '../../test/helpers'

function unit(id: string): OrgUnit {
  const found = ORG_UNITS.find((candidate) => candidate.id === id)
  if (!found) throw new Error(`no fixture for ${id}`)
  return found
}

function detailRoutes(
  id: string,
  options: {
    etag?: string
    placements?: Placement[]
    clinics?: Clinic[]
    extra?: Route[]
  } = {},
): Route[] {
  const target = unit(id)
  return [
    ...baseRoutes(ADMINISTRATOR),
    ...orgRoutes(),
    {
      path: `/v1/org-units/${id}`,
      respond: () => jsonResponse(target, { headers: { ETag: options.etag ?? `"${target.version}"` } }),
    },
    {
      path: `/v1/org-units/${id}/placements`,
      respond: () => jsonResponse({ data: options.placements ?? [] }),
    },
    { path: '/v1/clinics', respond: () => jsonResponse({ data: options.clinics ?? [] }) },
    ...(options.extra ?? []),
  ]
}

describe('where the unit sits', () => {
  it('resolves the id path into a trail of names', async () => {
    mockFetch(detailRoutes(HOUSTON_ID))

    renderApp(`/organization/${HOUSTON_ID}`)

    await screen.findByRole('heading', { name: 'Houston' })

    // `path` is ids, so this only works if they were looked up in the collection.
    const trail = screen.getByRole('navigation', { name: /where this unit sits/i })
    expect(within(trail).getByRole('link', { name: 'Crescendo' })).toHaveAttribute(
      'href',
      `/organization/${ROOT_ID}`,
    )
    expect(within(trail).getByRole('link', { name: 'Gulf Coast' })).toHaveAttribute(
      'href',
      `/organization/${GULF_COAST_ID}`,
    )
    expect(within(trail).getByText('Houston')).toHaveAttribute('aria-current', 'page')
  })

  it('shows the level from the reference data, with what that level means', async () => {
    mockFetch(detailRoutes(GULF_COAST_ID))

    renderApp(`/organization/${GULF_COAST_ID}`)

    await screen.findByRole('heading', { name: 'Gulf Coast' })
    expect(screen.getByText('Area')).toBeInTheDocument()
    expect(screen.getByText(/a group of markets/i)).toBeInTheDocument()
  })

  it('lists what sits inside it, and says so plainly when nothing does', async () => {
    mockFetch(detailRoutes(GULF_COAST_ID))

    renderApp(`/organization/${GULF_COAST_ID}`)

    await screen.findByRole('heading', { name: 'Gulf Coast' })
    const inside = screen.getByRole('table', { name: /everything inside gulf coast/i })
    const names = within(inside)
      .getAllByRole('rowheader')
      .map((cell) => cell.textContent?.replace(/,.*$/, ''))
    expect(names).toEqual(['Houston', 'New Orleans'])
  })

  it('tells a leaf level that nothing can sit inside it', async () => {
    mockFetch(detailRoutes(DENVER_ID))

    renderApp(`/organization/${DENVER_ID}`)

    await screen.findByRole('heading', { name: 'Denver' })
    expect(screen.getByText(/^Market is the last level/)).toBeInTheDocument()
    expect(screen.queryByRole('link', { name: /add inside this/i })).not.toBeInTheDocument()
  })
})

describe('moving a unit', () => {
  it('sends the version it read and lands on the new parent', async () => {
    const fetchMock = mockFetch(
      detailRoutes(HOUSTON_ID, {
        etag: '"3"',
        extra: [
          {
            method: 'POST',
            path: `/v1/org-units/${HOUSTON_ID}/move`,
            respond: () =>
              jsonResponse(
                { ...unit(HOUSTON_ID), parent_id: MOUNTAIN_WEST_ID, version: 4 },
                { headers: { ETag: '"4"' } },
              ),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)

    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')

    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')
    await user.click(await screen.findByRole('option', { name: /Mountain West/ }))

    // The move is restated as a sentence before it is confirmed.
    await waitFor(() =>
      expect(dialog).toHaveTextContent(
        /Houston moves out of Gulf Coast and into Mountain West, effective today/i,
      ),
    )

    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    await waitFor(() => expect(fetchMock.callsTo(/\/move$/, 'POST')).toHaveLength(1))
    const call = fetchMock.callsTo(/\/move$/, 'POST')[0]
    expect(call?.headers.get('If-Match')).toBe('"3"')
    expect(call?.body).toEqual({ parent_id: MOUNTAIN_WEST_ID })
  })

  it('passes the effective date through when one is given', async () => {
    const fetchMock = mockFetch(
      detailRoutes(HOUSTON_ID, {
        etag: '"3"',
        extra: [
          {
            method: 'POST',
            path: `/v1/org-units/${HOUSTON_ID}/move`,
            respond: () => jsonResponse(unit(HOUSTON_ID), { headers: { ETag: '"4"' } }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)

    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')

    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')
    await user.click(await screen.findByRole('option', { name: /Mountain West/ }))

    const date = within(dialog).getByLabelText(/effective from/i)
    await user.type(date, '2026-09-01')

    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    await waitFor(() => expect(fetchMock.callsTo(/\/move$/, 'POST')).toHaveLength(1))
    expect(fetchMock.callsTo(/\/move$/, 'POST')[0]?.body).toEqual({
      parent_id: MOUNTAIN_WEST_ID,
      effective_from: '2026-09-01',
    })
  })

  it('explains a conflict in words and offers a reload, with no status code anywhere', async () => {
    mockFetch(
      detailRoutes(HOUSTON_ID, {
        etag: '"3"',
        extra: [
          {
            method: 'POST',
            path: `/v1/org-units/${HOUSTON_ID}/move`,
            respond: () =>
              problemResponse({
                type: 'https://api.crescendoaba.com/problems/precondition-failed',
                title: 'The precondition in If-Match failed.',
                status: 412,
                detail: 'The resource has changed since the ETag you supplied. Re-read it and retry.',
              }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)

    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')

    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')
    await user.click(await screen.findByRole('option', { name: /Mountain West/ }))
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/someone changed this unit first/i)
    expect(alert).toHaveTextContent(/it was not moved/i)
    expect(alert).not.toHaveTextContent('412')
    expect(within(alert).getByRole('button', { name: /reload this unit/i })).toBeInTheDocument()
  })

  /*
   * Verified against the running API: a move effective on the very day the
   * current placement began is refused, and the server points the message at
   * /effective_from rather than /parent_id. A handler that only read
   * /parent_id would show "1 field failed validation" and explain nothing.
   */
  it('shows the server message whichever field it was pointed at', async () => {
    mockFetch(
      detailRoutes(HOUSTON_ID, {
        etag: '"3"',
        extra: [
          {
            method: 'POST',
            path: `/v1/org-units/${HOUSTON_ID}/move`,
            respond: () =>
              problemResponse({
                type: 'https://api.crescendoaba.com/problems/validation-error',
                title: 'Your request is not valid.',
                status: 422,
                detail: '1 field failed validation.',
                errors: [
                  {
                    pointer: '/effective_from',
                    detail:
                      'this unit has been under its current parent since 2026-09-01, so a move effective 2026-09-01 would erase that period rather than end it.',
                  },
                ],
              }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)

    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')
    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')
    await user.click(await screen.findByRole('option', { name: /Mountain West/ }))
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/would erase that period rather than end it/i)
    expect(alert).not.toHaveTextContent(/1 field failed validation/i)
  })

  it('offers only the levels a unit could legally sit under', async () => {
    mockFetch(detailRoutes(HOUSTON_ID))
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)

    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')

    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')

    // A market sits under an area. The root is the wrong level, the other
    // markets are the same level, and Gulf Coast is where it already is, so
    // none of them are on offer to be refused later.
    const listbox = await screen.findByRole('listbox')
    const options = within(listbox)
      .getAllByRole('option')
      .map((option) => option.textContent ?? '')
    expect(options).toHaveLength(1)
    expect(options[0]).toMatch(/Mountain West/)
  })

  it('says plainly when a unit has nowhere else it could go', async () => {
    mockFetch(detailRoutes(GULF_COAST_ID))
    const user = userEvent.setup()

    renderApp(`/organization/${GULF_COAST_ID}`)

    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')

    // The only unit at the level above is the one it already sits in, so there
    // is no choice to make. The dialog says why and offers a way out instead of
    // a filled button that cannot be pressed.
    expect(dialog).toHaveTextContent(/there is nowhere else for this to go/i)
    expect(within(dialog).queryByRole('button', { name: /move it/i })).not.toBeInTheDocument()
    expect(within(dialog).getByRole('button', { name: /close/i })).toBeInTheDocument()
    // No article invented in front of a label that comes from reference data.
    expect(dialog.textContent ?? '').not.toMatch(/\ba (area|hour|honest)/i)
  })
})

describe('retiring a unit', () => {
  it('asks first, calls it retiring, and says the history is kept', async () => {
    const fetchMock = mockFetch(
      detailRoutes(DENVER_ID, {
        etag: '"1"',
        extra: [
          {
            method: 'DELETE',
            path: `/v1/org-units/${DENVER_ID}`,
            respond: () => emptyResponse(204),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${DENVER_ID}`)

    await user.click(await screen.findByRole('button', { name: /^retire$/i }))
    const dialog = await screen.findByRole('dialog')

    expect(dialog).toHaveTextContent(/Retire Denver\?/)
    expect(dialog).toHaveTextContent(/nothing is deleted/i)
    expect(dialog).toHaveTextContent(/full placement history are kept/i)
    // Nothing on this path uses the word delete.
    expect(dialog.textContent ?? '').not.toMatch(/\bdelete\b/i)

    // Nothing has been sent by merely opening the dialog.
    expect(fetchMock.callsTo(/org-units/, 'DELETE')).toHaveLength(0)

    await user.click(within(dialog).getByRole('button', { name: /retire it/i }))

    await waitFor(() =>
      expect(fetchMock.callsTo(`/v1/org-units/${DENVER_ID}`, 'DELETE')).toHaveLength(1),
    )
    expect(fetchMock.callsTo(`/v1/org-units/${DENVER_ID}`, 'DELETE')[0]?.headers.get('If-Match')).toBe(
      '"1"',
    )
  })

  it('refuses while units still sit inside, and says which ones to deal with', async () => {
    const fetchMock = mockFetch(detailRoutes(GULF_COAST_ID, { etag: '"2"' }))
    const user = userEvent.setup()

    renderApp(`/organization/${GULF_COAST_ID}`)

    await user.click(await screen.findByRole('button', { name: /^retire$/i }))
    const dialog = await screen.findByRole('dialog')

    expect(dialog).toHaveTextContent(/2 units still sit inside Gulf Coast/i)
    expect(dialog).toHaveTextContent(/move them somewhere else or retire them first/i)
    expect(within(dialog).getByRole('button', { name: /retire it/i })).toBeDisabled()

    await user.click(within(dialog).getByRole('button', { name: /retire it/i }))
    expect(fetchMock.callsTo(/org-units/, 'DELETE')).toHaveLength(0)
  })

  it('explains the server refusing it too, in case the tree changed underneath', async () => {
    mockFetch(
      detailRoutes(DENVER_ID, {
        etag: '"1"',
        extra: [
          {
            method: 'DELETE',
            path: `/v1/org-units/${DENVER_ID}`,
            respond: () =>
              problemResponse({
                type: 'https://api.crescendoaba.com/problems/validation-error',
                title: 'Your request is not valid.',
                status: 422,
                detail: 'Retire or move the units under this one first.',
              }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${DENVER_ID}`)

    await user.click(await screen.findByRole('button', { name: /^retire$/i }))
    const dialog = await screen.findByRole('dialog')
    await user.click(within(dialog).getByRole('button', { name: /retire it/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/it was not retired/i)
    expect(alert).toHaveTextContent(/retire or move the units under this one first/i)
    expect(alert).not.toHaveTextContent('422')
  })

  it('offers no write actions at all on a unit that is already retired', async () => {
    const retired = makeOrgUnit({
      id: NEW_ORLEANS_ID,
      name: 'New Orleans',
      code: null,
      parent_id: GULF_COAST_ID,
      path: `/${ROOT_ID}/${GULF_COAST_ID}/${NEW_ORLEANS_ID}/`,
      retired_at: '2026-07-30T10:00:00Z',
    })

    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/org-unit-types', respond: () => jsonResponse({ data: [] }) },
      {
        path: '/v1/org-units',
        respond: () =>
          jsonResponse({
            data: ORG_UNITS.map((one) => (one.id === NEW_ORLEANS_ID ? retired : one)),
          }),
      },
      {
        path: `/v1/org-units/${NEW_ORLEANS_ID}`,
        respond: () => jsonResponse(retired, { headers: { ETag: '"2"' } }),
      },
      { path: `/v1/org-units/${NEW_ORLEANS_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(`/organization/${NEW_ORLEANS_ID}`)

    await screen.findByRole('heading', { name: 'New Orleans' })
    expect(screen.getByText(/this unit is retired/i)).toBeInTheDocument()
    expect(screen.getByText(/its record and its history are kept/i)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /^retire$/i })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /^move$/i })).not.toBeInTheDocument()
  })
})

describe('the placement history', () => {
  const MOVED = makePlacement({
    id: '0192d000-0000-7000-8000-00000000000a',
    parent_id: GULF_COAST_ID,
    effective_from: '2026-02-11',
    effective_to: '2026-06-18',
    recorded_at: '2026-02-11T09:14:02Z',
  })

  const CURRENT = makePlacement({
    id: '0192d000-0000-7000-8000-00000000000b',
    parent_id: MOUNTAIN_WEST_ID,
    effective_from: '2026-06-18',
    effective_to: null,
    recorded_at: '2026-06-18T16:40:11Z',
  })

  const CORRECTED = makePlacement({
    id: '0192d000-0000-7000-8000-00000000000c',
    parent_id: MOUNTAIN_WEST_ID,
    effective_from: '2026-05-01',
    effective_to: null,
    recorded_at: '2026-05-01T08:00:00Z',
    superseded_at: '2026-05-02T09:30:00Z',
    superseded_by: ADMINISTRATOR.id,
    note: 'Recorded against the wrong area.',
  })

  it('shows each parent by name, with the one it is in now marked as current', async () => {
    mockFetch(detailRoutes(HOUSTON_ID, { placements: [MOVED, CURRENT] }))

    renderApp(`/organization/${HOUSTON_ID}`)

    const history = await screen.findByRole('table', { name: /placement history/i })
    expect(within(history).getByRole('rowheader', { name: /Gulf Coast/ })).toBeInTheDocument()
    expect(within(history).getByRole('rowheader', { name: /Mountain West/ })).toBeInTheDocument()
    expect(within(history).getByText('Still here')).toBeInTheDocument()
  })

  it('asks the server for corrected rows and marks them as corrections, not as endings', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () => jsonResponse(unit(HOUSTON_ID), { headers: { ETag: '"3"' } }),
      },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
      {
        path: `/v1/org-units/${HOUSTON_ID}/placements`,
        respond: (call) =>
          jsonResponse({
            data: call.url.includes('include_superseded=true')
              ? [CORRECTED, MOVED, CURRENT]
              : [MOVED, CURRENT],
          }),
      },
    ])
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)

    await screen.findByRole('table', { name: /placement history/i })
    expect(screen.queryByText(/^Corrected/)).not.toBeInTheDocument()

    await user.click(screen.getByRole('checkbox', { name: /include corrected entries/i }))

    // The word, not just a strikethrough, and dated so it can be told from the
    // move that legitimately ended a placement.
    expect(await screen.findByText(/^Corrected/)).toBeInTheDocument()
    expect(fetchMock.callsTo(/include_superseded=true/).length).toBeGreaterThan(0)
  })

  it('says what a placement is when a unit has no history yet', async () => {
    mockFetch(detailRoutes(DENVER_ID, { placements: [] }))

    renderApp(`/organization/${DENVER_ID}`)

    expect(await screen.findByText('No placements recorded')).toBeInTheDocument()
    expect(screen.getByText(/whenever this unit is created or moved/i)).toBeInTheDocument()
  })
})

describe('a unit that is not there', () => {
  it('says so and points at the organization rather than showing a status code', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/not-found',
            title: 'Not Found',
            status: 404,
            detail: 'No such resource.',
          }),
      },
      { path: `/v1/org-units/${HOUSTON_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(`/organization/${HOUSTON_ID}`)

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/that unit is not here/i)
    expect(alert).not.toHaveTextContent('404')
  })
})

/*
 * The clinics under a unit are the point of the unit. They come from the same
 * subtree filter the clinic list uses, because an area holds no clinic directly
 * and a question asked of the direct children would answer nothing.
 */
describe('the clinics under a unit', () => {
  const HOUSTON_CLINIC = makeClinic({
    id: '0192b000-0000-7000-8000-00000000000a',
    name: 'Westheimer Center',
    org_unit_id: HOUSTON_ID,
    addr_locality: 'Houston',
    addr_region: 'TX',
    capacity: 40,
  })

  const NEW_ORLEANS_CLINIC = makeClinic({
    id: '0192b000-0000-7000-8000-00000000000b',
    name: 'Metairie Center',
    status: 'planned',
    org_unit_id: NEW_ORLEANS_ID,
    addr_locality: 'Metairie',
    addr_region: 'LA',
    capacity: 24,
  })

  it('asks for the whole subtree, not the unit alone', async () => {
    const fetchMock = mockFetch(
      detailRoutes(GULF_COAST_ID, { clinics: [HOUSTON_CLINIC, NEW_ORLEANS_CLINIC] }),
    )

    renderApp(`/organization/${GULF_COAST_ID}`)

    await screen.findByRole('heading', { name: 'Gulf Coast' })
    await waitFor(() =>
      expect(fetchMock.callsTo(new RegExp(`org_unit=${GULF_COAST_ID}`)).length).toBeGreaterThan(0),
    )

    const table = await screen.findByRole('table', { name: /clinics in gulf coast/i })
    expect(within(table).getByRole('link', { name: 'Westheimer Center' })).toHaveAttribute(
      'href',
      `/clinics/${HOUSTON_CLINIC.id}`,
    )
    expect(within(table).getByRole('link', { name: 'Metairie Center' })).toBeInTheDocument()
  })

  it('counts them and hands the same question to the clinic list', async () => {
    mockFetch(detailRoutes(GULF_COAST_ID, { clinics: [HOUSTON_CLINIC, NEW_ORLEANS_CLINIC] }))

    renderApp(`/organization/${GULF_COAST_ID}`)

    expect(await screen.findByText(/^2 clinics/)).toBeInTheDocument()
    expect(screen.getByRole('link', { name: /see them in the clinic list/i })).toHaveAttribute(
      'href',
      `/clinics?org_unit=${GULF_COAST_ID}`,
    )
  })

  it('says plainly when a unit has none, without calling it a failure', async () => {
    mockFetch(detailRoutes(DENVER_ID, { clinics: [] }))

    renderApp(`/organization/${DENVER_ID}`)

    await screen.findByRole('heading', { name: 'Denver' })
    expect(screen.getByText('No clinics here yet')).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
  })

  it('keeps a failure to the clinics alone, leaving the rest of the unit readable', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () => jsonResponse(unit(HOUSTON_ID), { headers: { ETag: '"3"' } }),
      },
      { path: `/v1/org-units/${HOUSTON_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      {
        path: '/v1/clinics',
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/internal-error',
            title: 'Internal Server Error',
            status: 500,
          }),
      },
    ])

    renderApp(`/organization/${HOUSTON_ID}`)

    expect(await screen.findByText(/the clinics could not be loaded/i)).toBeInTheDocument()
    // The unit itself is still fully readable.
    expect(screen.getByRole('heading', { name: 'Houston' })).toBeInTheDocument()
    expect(screen.getByRole('navigation', { name: /where this unit sits/i })).toBeInTheDocument()
  })
})
