// ABOUTME: Renaming a unit: only the changed members travel, and a conflict is explained.
// ABOUTME: There is no parent field here, which the first test asserts rather than assumes.

import { describe, expect, it } from 'vitest'
import { screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import {
  ADMINISTRATOR,
  HOUSTON_ID,
  ORG_UNITS,
  VIEWER,
  baseRoutes,
  jsonResponse,
  mockFetch,
  orgRoutes,
  problemResponse,
  renderApp,
} from '../../test/helpers'
import type { Route } from '../../test/helpers'

const HOUSTON = ORG_UNITS.find((unit) => unit.id === HOUSTON_ID)

function renameRoutes(extra: Route[] = [], etag = '"3"'): Route[] {
  return [
    ...baseRoutes(ADMINISTRATOR),
    ...orgRoutes(),
    {
      path: `/v1/org-units/${HOUSTON_ID}`,
      respond: () => jsonResponse(HOUSTON, { headers: { ETag: etag } }),
    },
    { path: `/v1/org-units/${HOUSTON_ID}/placements`, respond: () => jsonResponse({ data: [] }) },
    ...extra,
  ]
}

describe('the rename screen', () => {
  it('offers a name and a code and nothing about where the unit sits', async () => {
    mockFetch(renameRoutes())

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    expect(await screen.findByLabelText(/name \(required\)/i)).toHaveValue('Houston')
    expect(screen.getByLabelText(/code/i)).toHaveValue('HOU')
    // Structure is not editable here, deliberately: the API refuses it too.
    expect(screen.queryByRole('combobox', { name: /goes inside/i })).not.toBeInTheDocument()
    expect(screen.getByText(/to change where it sits, use move on its own screen/i)).toBeInTheDocument()
  })

  it('sends only the members that changed, with the version it read', async () => {
    const fetchMock = mockFetch(
      renameRoutes([
        {
          method: 'PATCH',
          path: `/v1/org-units/${HOUSTON_ID}`,
          respond: () =>
            jsonResponse({ ...HOUSTON, name: 'Greater Houston', version: 4 }, { headers: { ETag: '"4"' } }),
        },
      ]),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    const name = await screen.findByLabelText(/name \(required\)/i)
    await user.clear(name)
    await user.type(name, 'Greater Houston')
    await user.click(screen.getByRole('button', { name: /save name/i }))

    await waitFor(() =>
      expect(fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')).toHaveLength(1),
    )
    const call = fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')[0]
    expect(call?.headers.get('If-Match')).toBe('"3"')
    expect(call?.headers.get('Content-Type')).toBe('application/merge-patch+json')
    // The code was untouched, so it does not travel.
    expect(call?.body).toEqual({ name: 'Greater Houston' })
  })

  it('clears a code by sending null, which is what a merge patch means by removal', async () => {
    const fetchMock = mockFetch(
      renameRoutes([
        {
          method: 'PATCH',
          path: `/v1/org-units/${HOUSTON_ID}`,
          respond: () => jsonResponse({ ...HOUSTON, code: null }, { headers: { ETag: '"4"' } }),
        },
      ]),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    await user.clear(await screen.findByLabelText(/code/i))
    await user.click(screen.getByRole('button', { name: /save name/i }))

    await waitFor(() =>
      expect(fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')).toHaveLength(1),
    )
    expect(fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')[0]?.body).toEqual({ code: null })
  })

  it('says there was nothing to save rather than sending an empty patch', async () => {
    const fetchMock = mockFetch(renameRoutes())
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    await screen.findByLabelText(/name \(required\)/i)
    await user.click(screen.getByRole('button', { name: /save name/i }))

    expect(await screen.findByText(/nothing to save/i)).toBeInTheDocument()
    expect(fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')).toHaveLength(0)
  })

  it('explains a conflict in words and offers both ways out, with no status code', async () => {
    let patches = 0
    const fetchMock = mockFetch(
      renameRoutes([
        {
          method: 'PATCH',
          path: `/v1/org-units/${HOUSTON_ID}`,
          respond: () => {
            patches += 1
            if (patches === 1) {
              return problemResponse({
                type: 'https://api.crescendoaba.com/problems/precondition-failed',
                title: 'The precondition in If-Match failed.',
                status: 412,
                detail: 'The resource has changed since the ETag you supplied. Re-read it and retry.',
              })
            }
            return jsonResponse({ ...HOUSTON, name: 'Greater Houston' }, { headers: { ETag: '"9"' } })
          },
        },
      ]),
    )
    const user = userEvent.setup()

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    const name = await screen.findByLabelText(/name \(required\)/i)
    await user.clear(name)
    await user.type(name, 'Greater Houston')
    await user.click(screen.getByRole('button', { name: /save name/i }))

    const alert = await screen.findByRole('alert')
    expect(alert).toHaveTextContent(/someone else changed this unit first/i)
    expect(alert).not.toHaveTextContent('412')
    expect(screen.getByRole('button', { name: /use my name anyway/i })).toBeInTheDocument()
    expect(screen.getByRole('link', { name: /see theirs first/i })).toBeInTheDocument()

    // Taking the first way out re-reads the unit and sends the same name again.
    await user.click(screen.getByRole('button', { name: /use my name anyway/i }))
    await waitFor(() =>
      expect(fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')).toHaveLength(2),
    )
    expect(fetchMock.callsTo(`/v1/org-units/${HOUSTON_ID}`, 'PATCH')[1]?.body).toEqual({
      name: 'Greater Houston',
    })
  })

  it('puts a server message on the field it came from', async () => {
    mockFetch(
      renameRoutes([
        {
          method: 'PATCH',
          path: `/v1/org-units/${HOUSTON_ID}`,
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

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    const name = await screen.findByLabelText(/name \(required\)/i)
    await user.clear(name)
    await user.type(name, 'A name the server does not like')
    await user.click(screen.getByRole('button', { name: /save name/i }))

    await waitFor(() => expect(name).toHaveAccessibleDescription(/1 to 200 characters/i))
    expect(name).toHaveAttribute('aria-invalid', 'true')
  })

  it('is refused outright for an account that cannot manage the organization', async () => {
    mockFetch([...baseRoutes(VIEWER), ...orgRoutes()])

    renderApp(`/organization/${HOUSTON_ID}/rename`)

    expect(
      await screen.findByText(/your account cannot rename organization units/i),
    ).toBeInTheDocument()
  })
})
