// ABOUTME: The accessibility pass: names on every control, keyboard operation, non-colour signals.
// ABOUTME: These are requirements for this audience, not nice-to-haves, so they are asserted.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  DENVER_ID,
  GULF_COAST_ID,
  HOUSTON_ID,
  ORG_UNITS,
  baseRoutes,
  jsonResponse,
  makeClinic,
  makeClinicPlacement,
  makePlacement,
  mockFetch,
  orgRoutes,
  renderApp,
} from '../test/helpers'

describe('form controls', () => {
  it('gives every control a visible label, and none of them a placeholder standing in for one', async () => {
    mockFetch(baseRoutes(ADMINISTRATOR))
    renderApp('/clinics/new')

    await screen.findByLabelText(/clinic name/i)

    const controls = [
      ...screen.getAllByRole('textbox'),
      ...screen.getAllByRole('combobox'),
    ]
    expect(controls.length).toBeGreaterThan(10)

    for (const control of controls) {
      expect(control).toHaveAccessibleName()
      expect(control).not.toHaveAttribute('placeholder')
    }
  })

  it('marks required fields in the label rather than with a bare asterisk', async () => {
    mockFetch(baseRoutes(ADMINISTRATOR))
    renderApp('/clinics/new')

    expect(await screen.findByLabelText(/clinic name \(required\)/i)).toBeInTheDocument()
    expect(screen.getByLabelText(/fax \(optional\)/i)).toBeInTheDocument()
  })

  it('reads out the format guidance along with the label', async () => {
    mockFetch(baseRoutes(ADMINISTRATOR))
    renderApp('/clinics/new')

    const phone = await screen.findByLabelText(/^phone/i)
    expect(phone).toHaveAccessibleDescription(/country code first, digits only/i)

    const npi = screen.getByLabelText(/npi/i)
    expect(npi).toHaveAccessibleDescription(/ten digits/i)
  })
})

describe('keyboard operation', () => {
  it('puts a skip link first, before the navigation', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [makeClinic()] }) },
    ])
    const user = userEvent.setup()

    renderApp('/clinics')
    await screen.findByRole('heading', { name: 'Clinics' })

    await user.tab()
    expect(screen.getByRole('link', { name: /skip to main content/i })).toHaveFocus()
  })

  it('drives the status filter entirely from the keyboard', async () => {
    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [makeClinic()] }) },
    ])
    const user = userEvent.setup()

    renderApp('/clinics')
    await screen.findByRole('heading', { name: 'Clinics' })

    const filter = screen.getByRole('combobox', { name: /filter by status/i })
    await waitFor(() => {
      filter.focus()
      expect(filter).toHaveFocus()
    })

    await user.keyboard('{ArrowDown}')

    const listbox = await screen.findByRole('listbox')
    // Every status in the reference data is offered, plus the unfiltered choice.
    expect(within(listbox).getByRole('option', { name: /^Open$/ })).toBeInTheDocument()
    expect(within(listbox).getAllByRole('option')).toHaveLength(5)

    // All statuses -> Planned -> Open -> Temporarily Closed, then commit.
    await user.keyboard('{ArrowDown}{ArrowDown}{ArrowDown}{Enter}')

    await waitFor(() => expect(filter).toHaveTextContent('Temporarily Closed'))

    // The filter reaches the API as a query parameter, not as client-side hiding.
    const filtered = fetchMock.callsTo(/status=temporarily_closed/)
    expect(filtered.length).toBeGreaterThan(0)
    expect(screen.getByRole('button', { name: /clear filter/i })).toBeInTheDocument()
  })

  it('returns focus to the button that opened a dialog', async () => {
    const clinic = makeClinic()
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/clinics/${clinic.id}`,
        respond: () => jsonResponse(clinic, { headers: { ETag: '"7"' } }),
      },
      {
        path: `/v1/clinics/${clinic.id}/placements`,
        respond: () => jsonResponse({ data: [makeClinicPlacement()] }),
      },
    ])
    const user = userEvent.setup()

    renderApp(`/clinics/${clinic.id}`)
    const trigger = await screen.findByRole('button', { name: /^delete$/i })

    await user.click(trigger)
    const dialog = await screen.findByRole('dialog')
    // Focus is inside the dialog, not left behind it.
    expect(dialog.contains(document.activeElement)).toBe(true)

    await user.click(within(dialog).getByRole('button', { name: /keep it/i }))
    expect(trigger).toHaveFocus()
  })
})

describe('signals that do not depend on colour', () => {
  it('spells out every status as text next to its shape', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: '/v1/clinics',
        respond: () =>
          jsonResponse({
            data: [
              makeClinic({ id: '0192b000-0000-7000-8000-00000000000a', status: 'open' }),
              makeClinic({ id: '0192b000-0000-7000-8000-00000000000b', status: 'closed' }),
              makeClinic({ id: '0192b000-0000-7000-8000-00000000000c', status: 'planned' }),
            ],
          }),
      },
    ])

    renderApp('/clinics')

    // Not a bare dot in any of the three cases.
    expect(await screen.findByText('Open')).toBeInTheDocument()
    expect(screen.getByText('Closed')).toBeInTheDocument()
    expect(screen.getByText('Planned')).toBeInTheDocument()
  })

  it('marks the current section with aria-current, not just a tint', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp('/clinics')

    const link = await screen.findByRole('link', { name: 'Clinics' })
    expect(link).toHaveAttribute('aria-current', 'page')
  })

  it('gives the table a caption and scoped headers', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [makeClinic()] }) },
    ])

    renderApp('/clinics')

    const table = await screen.findByRole('table')
    expect(table).toHaveAccessibleName(/clinics/i)
    for (const header of within(table).getAllByRole('columnheader')) {
      expect(header).toHaveAttribute('scope', 'col')
    }
    expect(within(table).getAllByRole('rowheader')[0]).toHaveAttribute('scope', 'row')
  })
})

/*
 * The organization tree is a table rather than a tree widget, so the things
 * asserted here are the ones that make that choice defensible: real headers on
 * both axes, a caption that says how to read the columns, the parent of each row
 * in text rather than in the layout, and no half-built tree role anywhere.
 */
describe('the organization hierarchy', () => {
  function orgUnit(id: string) {
    const found = ORG_UNITS.find((unit) => unit.id === id)
    if (!found) throw new Error(`no fixture for ${id}`)
    return found
  }

  it('carries the structure in table semantics rather than in an indent', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization')

    const table = await screen.findByRole('table')
    // The caption says how to read the columns, which is the whole reading rule.
    expect(table).toHaveAccessibleName(/each unit sits in the column for its own level/i)

    for (const header of within(table).getAllByRole('columnheader')) {
      expect(header).toHaveAttribute('scope', 'col')
    }
    for (const header of within(table).getAllByRole('rowheader')) {
      expect(header).toHaveAttribute('scope', 'row')
    }
  })

  it('builds no half-finished tree widget', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization')

    const table = await screen.findByRole('table')
    // A tree role without roving tabindex and arrow keys is worse than none, so
    // there is none. Same for the attributes that only mean anything inside one,
    // and for the roving tabindex a tree would have to manage.
    expect(screen.queryByRole('tree')).not.toBeInTheDocument()
    expect(screen.queryByRole('treeitem')).not.toBeInTheDocument()
    expect(table.querySelector('[aria-level]')).toBeNull()
    expect(table.querySelector('[aria-expanded]')).toBeNull()
    expect(table.querySelector('[tabindex]')).toBeNull()
  })

  it('reaches every unit with the tab key alone, in reading order', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])
    const user = userEvent.setup()

    renderApp('/organization')
    await screen.findByRole('table')

    // Skip link, Clinics, Organization, theme, user menu, New unit, retired
    // toggle, then the units in tree order. Nothing is reachable only by mouse.
    const reached: string[] = []
    for (let step = 0; step < 14; step += 1) {
      await user.tab()
      const active = document.activeElement
      if (active?.tagName === 'A' && active.closest('table')) {
        reached.push(active.textContent ?? '')
      }
    }
    expect(reached).toEqual([
      'Crescendo',
      'Gulf Coast',
      'Houston',
      'New Orleans',
      'Mountain West',
      'Denver',
    ])
  })

  it('marks a retired unit with a word as well as a tint, in the tree and on the unit', async () => {
    const retired = { ...orgUnit(DENVER_ID), retired_at: '2026-07-30T10:00:00Z' }
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(ORG_UNITS.map((unit) => (unit.id === DENVER_ID ? retired : unit))),
      {
        path: `/v1/org-units/${DENVER_ID}`,
        respond: () => jsonResponse(retired, { headers: { ETag: '"2"' } }),
      },
      { path: `/v1/org-units/${DENVER_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(`/organization/${DENVER_ID}`)

    await screen.findByRole('heading', { name: 'Denver' })
    expect(screen.getByText('Retired')).toBeInTheDocument()
  })

  it('marks a corrected placement with a rule and the word, never the tint alone', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () => jsonResponse(orgUnit(HOUSTON_ID), { headers: { ETag: '"3"' } }),
      },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
      {
        path: `/v1/org-units/${HOUSTON_ID}/placements`,
        respond: () =>
          jsonResponse({
            data: [
              makePlacement({
                superseded_at: '2026-05-02T09:30:00Z',
                superseded_by: ADMINISTRATOR.id,
              }),
            ],
          }),
      },
    ])

    renderApp(`/organization/${HOUSTON_ID}`)

    expect(await screen.findByText(/^Corrected/)).toBeInTheDocument()
  })

  it('gives the trail a name and marks the unit you are on', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () => jsonResponse(orgUnit(HOUSTON_ID), { headers: { ETag: '"3"' } }),
      },
      { path: `/v1/org-units/${HOUSTON_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(`/organization/${HOUSTON_ID}`)

    const trail = await screen.findByRole('navigation', { name: /where this unit sits/i })
    expect(within(trail).getByText('Houston')).toHaveAttribute('aria-current', 'page')
  })

  it('returns focus to the button that opened the move dialog', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () => jsonResponse(orgUnit(HOUSTON_ID), { headers: { ETag: '"3"' } }),
      },
      { path: `/v1/org-units/${HOUSTON_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}`)
    const trigger = await screen.findByRole('button', { name: /^move$/i })

    await user.click(trigger)
    const dialog = await screen.findByRole('dialog')
    expect(dialog.contains(document.activeElement)).toBe(true)

    await user.click(within(dialog).getByRole('button', { name: /cancel/i }))
    expect(trigger).toHaveFocus()
  })

  it('labels every control on the organization forms and uses no placeholder as a label', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization/new')

    await screen.findByLabelText(/name \(required\)/i)

    const controls = [...screen.getAllByRole('textbox'), ...screen.getAllByRole('combobox')]
    expect(controls.length).toBeGreaterThan(2)
    for (const control of controls) {
      expect(control).toHaveAccessibleName()
      expect(control).not.toHaveAttribute('placeholder')
    }

    // The required marker is separated from the label in the accessible name,
    // not glued to it.
    expect(screen.getByRole('combobox', { name: 'Goes inside (required)' })).toBeInTheDocument()
  })

  it('keeps the retired filter a labelled checkbox rather than a bare toggle', async () => {
    mockFetch([...baseRoutes(ADMINISTRATOR), ...orgRoutes()])

    renderApp('/organization')

    await screen.findByRole('table')
    const toggle = screen.getByRole('checkbox', { name: /include retired units/i })
    expect(toggle).toHaveAccessibleName()
    expect(toggle).not.toBeChecked()
  })

  it('announces the loading region once instead of reading empty boxes', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      { path: '/v1/org-unit-types', respond: () => jsonResponse({ data: [] }) },
      {
        path: '/v1/org-units',
        respond: () => new Promise(() => undefined) as unknown as Response,
      },
    ])

    renderApp('/organization')

    expect(await screen.findByText('Loading the organization')).toBeInTheDocument()
  })

  it('describes the unit table on a unit screen too', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${GULF_COAST_ID}`,
        respond: () => jsonResponse(orgUnit(GULF_COAST_ID), { headers: { ETag: '"2"' } }),
      },
      { path: `/v1/org-units/${GULF_COAST_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp(`/organization/${GULF_COAST_ID}`)

    const inside = await screen.findByRole('table', { name: /everything inside gulf coast/i })
    expect(inside).toBeInTheDocument()
  })
})

describe('the theme choice', () => {
  it('stamps the root element and remembers the decision', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])
    const user = userEvent.setup()

    renderApp('/clinics')
    await screen.findByRole('heading', { name: 'Clinics' })

    // Nothing stamped means "follow the system", which is the default.
    expect(document.documentElement.hasAttribute('data-theme')).toBe(false)

    await user.click(screen.getByRole('button', { name: /theme: match system/i }))
    await user.click(await screen.findByRole('menuitemradio', { name: 'Dark' }))

    expect(document.documentElement).toHaveAttribute('data-theme', 'dark')
    expect(localStorage.getItem('crescendo.theme')).toBe('dark')
  })
})

/*
 * Where a clinic sits is navigation, and the move that changes it is a dialog.
 * Both have to announce what they are: a trail with no name is a list of links
 * with no reason, and a filter with no name is a combobox that reads as "blank".
 */
describe('a clinic in the organization', () => {
  function clinicRoutes(clinic = makeClinic()) {
    return [
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/clinics/${clinic.id}`,
        respond: () => jsonResponse(clinic, { headers: { ETag: '"7"' } }),
      },
      {
        path: `/v1/clinics/${clinic.id}/placements`,
        respond: () => jsonResponse({ data: [makeClinicPlacement()] }),
      },
    ]
  }

  it('names the trail and reaches every step of it with the tab key', async () => {
    const clinic = makeClinic()
    mockFetch(clinicRoutes(clinic))

    renderApp(`/clinics/${clinic.id}`)
    await screen.findByRole('heading', { name: 'Cedar Park Center' })

    const trail = screen.getByRole('navigation', { name: /where this clinic sits/i })
    const steps = within(trail).getAllByRole('link')
    expect(steps).toHaveLength(3)
    for (const step of steps) {
      expect(step).toHaveAccessibleName()
      expect(step).not.toHaveAttribute('tabindex')
    }
  })

  it('returns focus to the button that opened the move dialog', async () => {
    const clinic = makeClinic()
    mockFetch(clinicRoutes(clinic))
    const user = userEvent.setup()

    renderApp(`/clinics/${clinic.id}`)
    const trigger = await screen.findByRole('button', { name: /^move$/i })

    await user.click(trigger)
    const dialog = await screen.findByRole('dialog')
    expect(dialog.contains(document.activeElement)).toBe(true)

    await user.click(within(dialog).getByRole('button', { name: /cancel/i }))
    expect(trigger).toHaveFocus()
  })

  it('separates the required marker from the label in the move dialog', async () => {
    const clinic = makeClinic()
    mockFetch(clinicRoutes(clinic))
    const user = userEvent.setup()

    renderApp(`/clinics/${clinic.id}`)
    await user.click(await screen.findByRole('button', { name: /^move$/i }))
    const dialog = await screen.findByRole('dialog')

    // Not "New home(required)": the separator is a text node between the spans.
    expect(within(dialog).getByRole('combobox', { name: 'New home (required)' })).toBeInTheDocument()
    expect(within(dialog).getByLabelText(/effective from \(optional\)/i)).toBeInTheDocument()
  })

  it('gives both list filters a name and drives the organization one by keyboard', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [makeClinic()] }) },
    ])
    const user = userEvent.setup()

    renderApp('/clinics')
    await screen.findByRole('heading', { name: 'Clinics' })

    const filters = screen.getAllByRole('combobox')
    expect(filters).toHaveLength(2)
    for (const filter of filters) {
      expect(filter).toHaveAccessibleName()
    }

    const place = screen.getByRole('combobox', { name: /filter by part of the organization/i })
    expect(place).toHaveAccessibleDescription(/everything below the unit you choose/i)

    await waitFor(() => {
      place.focus()
      expect(place).toHaveFocus()
    })
    await user.keyboard('{ArrowDown}')
    expect(await screen.findByRole('listbox')).toBeInTheDocument()
  })

  it('gives the clinics under a unit a caption and headers on both axes', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      ...orgRoutes(),
      {
        path: `/v1/org-units/${HOUSTON_ID}`,
        respond: () =>
          jsonResponse(
            ORG_UNITS.find((unit) => unit.id === HOUSTON_ID),
            { headers: { ETag: '"3"' } },
          ),
      },
      { path: `/v1/org-units/${HOUSTON_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [makeClinic()] }) },
    ])

    renderApp(`/organization/${HOUSTON_ID}`)

    const table = await screen.findByRole('table', { name: /clinics in houston/i })
    for (const header of within(table).getAllByRole('columnheader')) {
      expect(header).toHaveAttribute('scope', 'col')
    }
    expect(within(table).getAllByRole('rowheader')[0]).toHaveAttribute('scope', 'row')
  })
})
