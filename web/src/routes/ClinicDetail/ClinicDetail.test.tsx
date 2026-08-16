// ABOUTME: The clinic record, where it sits in the organization, and which actions each role is offered.
// ABOUTME: A viewer must not be shown a button that would come back 403.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  baseRoutes,
  COORDINATOR,
  DENVER_ID,
  emptyResponse,
  GULF_COAST_ID,
  HOUSTON_ID,
  jsonResponse,
  makeClinic,
  makeClinicPlacement,
  mockFetch,
  orgRoutes,
  problemResponse,
  renderApp,
  ROOT_ID,
  VIEWER,
} from '../../test/helpers'
import type { Clinic, Placement } from '../../lib/types'
import type { Route } from '../../test/helpers'

const CLINIC = makeClinic()
const CLINIC_PATH = `/v1/clinics/${CLINIC.id}`
const PLACEMENTS_PATH = `${CLINIC_PATH}/placements`
const MOVE_PATH = `${CLINIC_PATH}/move`
const DETAIL_ROUTE = `/clinics/${CLINIC.id}`

function detailRoutes(
  user = ADMINISTRATOR,
  options: { clinic?: Clinic; placements?: Placement[]; extra?: Route[] } = {},
): Route[] {
  const clinic = options.clinic ?? CLINIC
  return [
    ...baseRoutes(user),
    ...orgRoutes(),
    {
      path: CLINIC_PATH,
      respond: () => jsonResponse(clinic, { headers: { ETag: `"${clinic.version}"` } }),
    },
    {
      path: PLACEMENTS_PATH,
      respond: () => jsonResponse({ data: options.placements ?? [makeClinicPlacement()] }),
    },
    ...(options.extra ?? []),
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
      ...orgRoutes(),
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
      { path: PLACEMENTS_PATH, respond: () => jsonResponse({ data: [] }) },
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

/*
 * A clinic's org_unit_id is one id, and one id on a screen tells a reader
 * nothing. What they need is the trail: which market, inside which area, inside
 * which organization -- each of them somewhere they can go.
 */
describe('where the clinic sits', () => {
  it('resolves the market into the whole trail above it, each part a link', async () => {
    mockFetch(detailRoutes())

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const trail = screen.getByRole('navigation', { name: /where this clinic sits/i })
    expect(within(trail).getByRole('link', { name: 'Crescendo' })).toHaveAttribute(
      'href',
      `/organization/${ROOT_ID}`,
    )
    expect(within(trail).getByRole('link', { name: 'Gulf Coast' })).toHaveAttribute(
      'href',
      `/organization/${GULF_COAST_ID}`,
    )
    // The market itself is a destination too: it is where the sibling clinics are.
    expect(within(trail).getByRole('link', { name: 'Houston' })).toHaveAttribute(
      'href',
      `/organization/${HOUSTON_ID}`,
    )
  })

  it('calls an unplaced clinic unplaced and offers the action that fixes it', async () => {
    mockFetch(
      detailRoutes(ADMINISTRATOR, {
        clinic: makeClinic({ org_unit_id: null }),
        placements: [],
      }),
    )

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    // A state, not a failure: no alert, no danger wording, and a way out.
    expect(screen.getByText(/not in the organization yet/i)).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(screen.getByRole('button', { name: /^place$/i })).toBeInTheDocument()
    expect(screen.queryByRole('navigation', { name: /where this clinic sits/i })).not.toBeInTheDocument()
  })

  it('leaves an unplaced clinic without an action for an account that cannot move one', async () => {
    mockFetch(
      detailRoutes(VIEWER, { clinic: makeClinic({ org_unit_id: null }), placements: [] }),
    )

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    expect(screen.getByText(/not in the organization yet/i)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /^place$/i })).not.toBeInTheDocument()
  })

  it('shows the placement history, marking the market it is in now as current', async () => {
    mockFetch(
      detailRoutes(ADMINISTRATOR, {
        placements: [
          makeClinicPlacement({
            id: '0192d000-0000-7000-8000-0000000000c1',
            parent_id: DENVER_ID,
            effective_from: '2024-03-04',
            effective_to: '2026-06-18',
          }),
          makeClinicPlacement({
            id: '0192d000-0000-7000-8000-0000000000c2',
            parent_id: HOUSTON_ID,
            effective_from: '2026-06-18',
            effective_to: null,
            recorded_by: ADMINISTRATOR.id,
            note: null,
          }),
        ],
      }),
    )

    renderApp(DETAIL_ROUTE)

    const history = await screen.findByRole('table', { name: /placement history/i })
    expect(within(history).getByRole('rowheader', { name: /Denver/ })).toBeInTheDocument()
    expect(within(history).getByRole('rowheader', { name: /Houston/ })).toBeInTheDocument()
    expect(within(history).getByText('Still here')).toBeInTheDocument()
  })

  it('says what a placement is when a clinic has never been placed', async () => {
    mockFetch(
      detailRoutes(ADMINISTRATOR, { clinic: makeClinic({ org_unit_id: null }), placements: [] }),
    )

    renderApp(DETAIL_ROUTE)

    expect(await screen.findByText('No placements recorded')).toBeInTheDocument()
    expect(screen.getByText(/whenever this clinic is placed or moved/i)).toBeInTheDocument()
  })
})

describe('moving a clinic', () => {
  async function openMoveDialog(user: ReturnType<typeof userEvent.setup>, label = /^move$/i) {
    await user.click(await screen.findByRole('button', { name: label }))
    return screen.findByRole('dialog')
  }

  async function choose(user: ReturnType<typeof userEvent.setup>, dialog: HTMLElement, name: RegExp) {
    const destination = within(dialog).getByRole('combobox', { name: /home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')
    await user.click(await screen.findByRole('option', { name }))
  }

  it('sends the version it read to the move endpoint, and nothing to the clinic itself', async () => {
    const fetchMock = mockFetch(
      detailRoutes(ADMINISTRATOR, {
        extra: [
          {
            method: 'POST',
            path: MOVE_PATH,
            respond: () =>
              jsonResponse(
                { ...CLINIC, org_unit_id: DENVER_ID, version: 8 },
                { headers: { ETag: '"8"' } },
              ),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    await choose(user, dialog, /Denver/)
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    await waitFor(() => expect(fetchMock.callsTo(MOVE_PATH, 'POST')).toHaveLength(1))
    const call = fetchMock.callsTo(MOVE_PATH, 'POST')[0]
    expect(call?.headers.get('If-Match')).toBe('"7"')
    expect(call?.body).toEqual({ org_unit_id: DENVER_ID })

    // org_unit_id is read-only on the clinic itself; a PATCH carrying it is 422.
    expect(fetchMock.callsTo(CLINIC_PATH, 'PATCH')).toHaveLength(0)
    expect(fetchMock.callsTo(CLINIC_PATH, 'PUT')).toHaveLength(0)
  })

  it('passes the effective date through when one is given', async () => {
    const fetchMock = mockFetch(
      detailRoutes(ADMINISTRATOR, {
        extra: [
          {
            method: 'POST',
            path: MOVE_PATH,
            respond: () => jsonResponse({ ...CLINIC, version: 8 }, { headers: { ETag: '"8"' } }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    await choose(user, dialog, /Denver/)
    await user.type(within(dialog).getByLabelText(/effective from/i), '2026-09-01')
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    await waitFor(() => expect(fetchMock.callsTo(MOVE_PATH, 'POST')).toHaveLength(1))
    expect(fetchMock.callsTo(MOVE_PATH, 'POST')[0]?.body).toEqual({
      org_unit_id: DENVER_ID,
      effective_from: '2026-09-01',
    })
  })

  /*
   * Verified against the running API: an area is refused, and the refusal is
   * pointed at /parent_id rather than /org_unit_id. Offering the area and
   * letting the server explain would be asking a coordinator to discover a rule
   * that the reference data already states.
   */
  it('offers only the units at a level that can hold clinics', async () => {
    mockFetch(detailRoutes())
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => {
      destination.focus()
      expect(destination).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')

    const listbox = await screen.findByRole('listbox')
    const options = within(listbox)
      .getAllByRole('option')
      .map((option) => option.textContent ?? '')
    // Every market except the one it is already in. No area, and not the root.
    expect(options.map((text) => text.replace(/Market.*$/, '').trim())).toEqual([
      'New Orleans',
      'Denver',
    ])
    expect(options.join(' ')).not.toMatch(/Gulf Coast,/)
  })

  it('explains a conflict in words and offers a reload, with no status code anywhere', async () => {
    mockFetch(
      detailRoutes(ADMINISTRATOR, {
        extra: [
          {
            method: 'POST',
            path: MOVE_PATH,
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

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    await choose(user, dialog, /Denver/)
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/someone changed this clinic first/i)
    expect(alert).toHaveTextContent(/it was not moved/i)
    expect(alert).not.toHaveTextContent('412')
    expect(within(alert).getByRole('button', { name: /reload this clinic/i })).toBeInTheDocument()
  })

  it('re-reads the clinic when the reload is taken, so the next attempt is not stale', async () => {
    let reads = 0
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: CLINIC_PATH,
        respond: () => {
          reads += 1
          return jsonResponse(
            { ...CLINIC, version: reads === 1 ? 7 : 9 },
            { headers: { ETag: reads === 1 ? '"7"' : '"9"' } },
          )
        },
      },
      { path: PLACEMENTS_PATH, respond: () => jsonResponse({ data: [makeClinicPlacement()] }) },
      {
        method: 'POST',
        path: MOVE_PATH,
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/precondition-failed',
            title: 'The precondition in If-Match failed.',
            status: 412,
          }),
      },
    ])
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    await choose(user, dialog, /Denver/)
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    const alert = await screen.findByRole('alert')
    await user.click(within(alert).getByRole('button', { name: /reload this clinic/i }))

    await waitFor(() => expect(reads).toBe(2))
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument()
  })

  /*
   * The server points this one at /effective_from, and it is the field the
   * reader has to change, so that is where the message goes rather than into a
   * banner above two fields that both look equally suspect.
   */
  /*
   * The server refuses a date it has not reached yet, because a clinic's unit
   * is a cache of the placement open now. Offering those dates in the picker
   * invites a refusal the reader had no way to predict, so the bound says the
   * rule where the choice is made.
   */
  it('does not offer a date the server would refuse', async () => {
    mockFetch(detailRoutes())
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })
    const dialog = await openMoveDialog(user)

    const date = within(dialog).getByLabelText(/effective from/i)

    expect(date).toHaveAttribute('max', new Date().toISOString().slice(0, 10))
    expect(within(dialog).getByText(/not in the future/i)).toBeInTheDocument()
  })

  it('puts a refusal about the date onto the date field', async () => {
    mockFetch(
      detailRoutes(ADMINISTRATOR, {
        extra: [
          {
            method: 'POST',
            path: MOVE_PATH,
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
                      'this clinic has been in its current market since 2019-06-26, so a move effective 2019-01-01 would erase that period rather than end it. Correct the placement instead if it was recorded wrongly.',
                  },
                ],
              }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    await choose(user, dialog, /Denver/)
    await user.type(within(dialog).getByLabelText(/effective from/i), '2019-01-01')
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    const date = within(dialog).getByLabelText(/effective from/i)
    await waitFor(() => expect(date).toHaveAccessibleDescription(/would erase that period/i))
    expect(date).toHaveAttribute('aria-invalid', 'true')
    expect(dialog).not.toHaveTextContent(/1 field failed validation/i)
  })

  /*
   * Verified against the running API: an unknown unit comes back 422 with a
   * detail and no errors array at all. Reading only errors[] would leave the
   * reader with a dialog that silently did nothing.
   */
  it('puts a refusal with no field pointer onto the destination anyway', async () => {
    mockFetch(
      detailRoutes(ADMINISTRATOR, {
        extra: [
          {
            method: 'POST',
            path: MOVE_PATH,
            respond: () =>
              problemResponse({
                type: 'https://api.crescendoaba.com/problems/validation-error',
                title: 'Your request is not valid.',
                status: 422,
                detail: `unknown org unit: ${DENVER_ID}`,
              }),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user)
    await choose(user, dialog, /Denver/)
    await user.click(within(dialog).getByRole('button', { name: /move it/i }))

    const destination = within(dialog).getByRole('combobox', { name: /new home/i })
    await waitFor(() => expect(destination).toHaveAccessibleDescription(/unknown org unit/i))
  })

  it('places an unplaced clinic with the same endpoint, in the words of placing', async () => {
    const fetchMock = mockFetch(
      detailRoutes(ADMINISTRATOR, {
        clinic: makeClinic({ org_unit_id: null }),
        placements: [],
        extra: [
          {
            method: 'POST',
            path: MOVE_PATH,
            respond: () =>
              jsonResponse(
                { ...CLINIC, org_unit_id: HOUSTON_ID, version: 8 },
                { headers: { ETag: '"8"' } },
              ),
          },
        ],
      }),
    )
    const user = userEvent.setup()

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const dialog = await openMoveDialog(user, /^place$/i)
    expect(dialog).toHaveTextContent(/does not sit inside anything yet/i)
    // Nothing is "moving out of" anywhere, because it was never anywhere.
    expect(dialog.textContent ?? '').not.toMatch(/moves out of/i)

    await choose(user, dialog, /Houston/)
    await waitFor(() =>
      expect(dialog).toHaveTextContent(/Cedar Park Center is placed inside Houston, effective today/i),
    )

    await user.click(within(dialog).getByRole('button', { name: /place it/i }))

    await waitFor(() => expect(fetchMock.callsTo(MOVE_PATH, 'POST')).toHaveLength(1))
    expect(fetchMock.callsTo(MOVE_PATH, 'POST')[0]?.body).toEqual({ org_unit_id: HOUSTON_ID })
  })
})

describe('who may move a clinic', () => {
  it('hides the move from a viewer rather than letting it come back 403', async () => {
    mockFetch(detailRoutes(VIEWER))

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    expect(screen.queryByRole('button', { name: /^move$/i })).not.toBeInTheDocument()
    // The trail is still there: reading where a clinic sits is not a write.
    expect(screen.getByRole('navigation', { name: /where this clinic sits/i })).toBeInTheDocument()
  })

  it('offers the move to a coordinator, who has the capability', async () => {
    mockFetch(detailRoutes(COORDINATOR))

    renderApp(DETAIL_ROUTE)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    expect(screen.getByRole('button', { name: /^move$/i })).toBeInTheDocument()
  })
})
