// ABOUTME: Editing a clinic: the merge patch it sends, 422 field errors, and the 412 conflict.
// ABOUTME: A rejected save must land on the inputs at fault, not in a banner that says "invalid".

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
} from '../../test/helpers'

const CLINIC = makeClinic()
const CLINIC_PATH = `/v1/clinics/${CLINIC.id}`
const EDIT_ROUTE = `/clinics/${CLINIC.id}/edit`

function readRoutes(version = CLINIC.version, clinic = CLINIC) {
  return [
    ...baseRoutes(ADMINISTRATOR),
    {
      path: CLINIC_PATH,
      respond: () => jsonResponse(clinic, { headers: { ETag: `"${version}"` } }),
    },
  ]
}

describe('saving a change', () => {
  it('sends only the fields that changed, with the version it read', async () => {
    const user = userEvent.setup()
    const fetchMock = mockFetch([
      ...readRoutes(),
      {
        method: 'PATCH',
        path: CLINIC_PATH,
        respond: () =>
          jsonResponse({ ...CLINIC, capacity: 60, version: 8 }, { headers: { ETag: '"8"' } }),
      },
    ])

    renderApp(EDIT_ROUTE)

    const capacity = await screen.findByLabelText(/capacity/i)
    await user.clear(capacity)
    await user.type(capacity, '60')
    await user.click(screen.getByRole('button', { name: /save changes/i }))

    await waitFor(() => expect(fetchMock.callsTo(CLINIC_PATH, 'PATCH')).toHaveLength(1))

    const [patch] = fetchMock.callsTo(CLINIC_PATH, 'PATCH')
    expect(patch?.headers.get('If-Match')).toBe('"7"')
    expect(patch?.headers.get('Content-Type')).toBe('application/merge-patch+json')
    // Only capacity. Resending the whole record would stamp over a colleague's
    // edit to a field this person never opened.
    expect(patch?.body).toEqual({ capacity: 60 })

    expect(await screen.findByRole('heading', { name: 'Cedar Park Center' })).toBeInTheDocument()
  })

  it('says nothing changed rather than sending an empty patch', async () => {
    const user = userEvent.setup()
    const fetchMock = mockFetch(readRoutes())

    renderApp(EDIT_ROUTE)
    await screen.findByLabelText(/capacity/i)

    await user.click(screen.getByRole('button', { name: /save changes/i }))

    expect(await screen.findByText('Nothing has changed yet')).toBeInTheDocument()
    expect(fetchMock.callsTo(CLINIC_PATH, 'PATCH')).toHaveLength(0)
  })
})

describe('a rejected save', () => {
  it('puts each server message on the input it came from', async () => {
    const user = userEvent.setup()

    mockFetch([
      ...readRoutes(),
      {
        method: 'PATCH',
        path: CLINIC_PATH,
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/validation-error',
            title: 'Your request is not valid.',
            status: 422,
            detail: '2 fields failed validation.',
            errors: [
              { pointer: '/capacity', detail: 'must be between 0 and 10000' },
              {
                pointer: '/phone',
                detail:
                  'must be an E.164 number such as +15125550101, with no spaces or punctuation',
              },
            ],
          }),
      },
    ])

    renderApp(EDIT_ROUTE)

    const capacity = await screen.findByLabelText(/capacity/i)
    await user.clear(capacity)
    await user.type(capacity, '99999')
    await user.click(screen.getByRole('button', { name: /save changes/i }))

    await waitFor(() => expect(capacity).toHaveAttribute('aria-invalid', 'true'))

    // The message is reachable from the input, not floating somewhere on the page.
    const capacityDescription = describedTextFor(capacity)
    expect(capacityDescription).toContain('must be between 0 and 10000')

    const phone = screen.getByLabelText(/^phone/i)
    expect(phone).toHaveAttribute('aria-invalid', 'true')
    expect(describedTextFor(phone)).toContain('must be an E.164 number such as +15125550101')

    // Untouched fields are not marked wrong.
    expect(screen.getByLabelText(/clinic name/i)).not.toHaveAttribute('aria-invalid')

    // The caret goes to the first thing that needs fixing.
    expect(capacity).toHaveFocus()

    expect(await screen.findByRole('alert')).toHaveTextContent(
      '2 fields need correcting before this can be saved',
    )
  })
})

describe('when someone else saved first', () => {
  it('explains the conflict in words and offers both ways out', async () => {
    const user = userEvent.setup()

    mockFetch([
      ...readRoutes(),
      {
        method: 'PATCH',
        path: CLINIC_PATH,
        respond: () =>
          problemResponse(
            {
              type: 'https://api.crescendoaba.com/problems/precondition-failed',
              title: 'The precondition in If-Match failed.',
              status: 412,
              detail: 'If-Match did not match the current ETag.',
            },
            { ETag: '"9"' },
          ),
      },
    ])

    renderApp(EDIT_ROUTE)

    const capacity = await screen.findByLabelText(/capacity/i)
    await user.clear(capacity)
    await user.type(capacity, '60')
    await user.click(screen.getByRole('button', { name: /save changes/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent('Someone else saved this clinic while you were editing')
    expect(alert).toHaveTextContent('Your edits have not been saved')
    // Never the bare status code.
    expect(alert.textContent).not.toMatch(/\b412\b/)
    expect(alert.textContent).not.toMatch(/precondition/i)

    expect(
      screen.getByRole('button', { name: /apply my changes to their version/i }),
    ).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /discard mine and reload/i })).toBeInTheDocument()

    // The typing is still on screen. Losing it here is the whole failure mode.
    expect(screen.getByLabelText(/capacity/i)).toHaveValue('60')
  })

  it('re-reads the record and applies the same edits against the new version', async () => {
    const user = userEvent.setup()
    let version = 7

    const fetchMock = mockFetch([
      ...baseRoutes(ADMINISTRATOR),
      {
        path: CLINIC_PATH,
        respond: () =>
          jsonResponse({ ...CLINIC, version }, { headers: { ETag: `"${version}"` } }),
      },
      {
        method: 'PATCH',
        path: CLINIC_PATH,
        respond: (call) => {
          if (call.headers.get('If-Match') !== `"${version}"`) {
            // Someone else's save landed between the read and this write.
            version = 9
            return problemResponse({
              type: 'https://api.crescendoaba.com/problems/precondition-failed',
              title: 'The precondition in If-Match failed.',
              status: 412,
            })
          }
          version += 1
          return jsonResponse(
            { ...CLINIC, capacity: 60, version },
            { headers: { ETag: `"${version}"` } },
          )
        },
      },
    ])

    renderApp(EDIT_ROUTE)

    const capacity = await screen.findByLabelText(/capacity/i)
    await user.clear(capacity)
    await user.type(capacity, '60')

    // Someone else saves in the gap between this page loading and this save.
    version = 8
    await user.click(screen.getByRole('button', { name: /save changes/i }))

    await screen.findByText('Someone else saved this clinic while you were editing')
    await user.click(screen.getByRole('button', { name: /apply my changes to their version/i }))

    await waitFor(() => expect(fetchMock.callsTo(CLINIC_PATH, 'PATCH')).toHaveLength(2))

    const retry = fetchMock.callsTo(CLINIC_PATH, 'PATCH')[1]
    expect(retry?.headers.get('If-Match')).toBe('"9"')
    expect(retry?.body).toEqual({ capacity: 60 })

    expect(await screen.findByRole('heading', { name: 'Cedar Park Center' })).toBeInTheDocument()
  })

  it('throws the edits away only when that is what was asked for', async () => {
    const user = userEvent.setup()

    mockFetch([
      ...readRoutes(),
      {
        method: 'PATCH',
        path: CLINIC_PATH,
        respond: () =>
          problemResponse({
            type: 'https://api.crescendoaba.com/problems/precondition-failed',
            title: 'The precondition in If-Match failed.',
            status: 412,
          }),
      },
    ])

    renderApp(EDIT_ROUTE)

    const capacity = await screen.findByLabelText(/capacity/i)
    await user.clear(capacity)
    await user.type(capacity, '60')
    await user.click(screen.getByRole('button', { name: /save changes/i }))

    await screen.findByText('Someone else saved this clinic while you were editing')
    await user.click(screen.getByRole('button', { name: /discard mine and reload/i }))

    // Back to what the server holds, which is the point of discarding.
    await waitFor(() => expect(screen.getByLabelText(/capacity/i)).toHaveValue('48'))
  })
})

/** The text a screen reader would read out after the input's own label. */
function describedTextFor(control: HTMLElement): string {
  const ids = (control.getAttribute('aria-describedby') ?? '').split(/\s+/).filter(Boolean)
  return ids
    .map((id) => document.getElementById(id)?.textContent ?? '')
    .join(' ')
}
