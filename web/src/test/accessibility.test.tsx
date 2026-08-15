// ABOUTME: The accessibility pass: names on every control, keyboard operation, non-colour signals.
// ABOUTME: These are requirements for this audience, not nice-to-haves, so they are asserted.

import { describe, expect, it } from 'vitest'
import { screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  baseRoutes,
  jsonResponse,
  makeClinic,
  mockFetch,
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
      {
        path: `/v1/clinics/${clinic.id}`,
        respond: () => jsonResponse(clinic, { headers: { ETag: '"7"' } }),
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
      { path: '/v1/clinics', respond: () => jsonResponse({ data: [] }) },
    ])

    renderApp('/clinics')

    const link = await screen.findByRole('link', { name: 'Clinics' })
    expect(link).toHaveAttribute('aria-current', 'page')
  })

  it('gives the table a caption and scoped headers', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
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

describe('the theme choice', () => {
  it('stamps the root element and remembers the decision', async () => {
    mockFetch([
      ...baseRoutes(ADMINISTRATOR),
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
