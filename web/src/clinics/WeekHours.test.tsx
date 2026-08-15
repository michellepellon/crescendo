// ABOUTME: Tests the week-hours editor's behaviour, not its drawing.
// ABOUTME: The properties worth pinning are the ones the old row editor had to validate.

import { useState } from 'react'
import { describe, expect, it } from 'vitest'
import { render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { WeekHours } from './WeekHours'
import type { ClinicHours } from '../lib/types'

/** A controlled host, so a test sees what a real caller would store. */
function Harness({ initial = [] as ClinicHours[] }) {
  const [hours, setHours] = useState<ClinicHours[]>(initial)
  return (
    <>
      <WeekHours hours={hours} onChange={setHours} errors={{}} />
      <output data-testid="stored">{JSON.stringify(hours)}</output>
    </>
  )
}

function stored(): ClinicHours[] {
  return JSON.parse(screen.getByTestId('stored').textContent || '[]')
}

const WEEKDAY = { day: 'monday', opens: '07:30', closes: '18:00' } as const

describe('WeekHours', () => {
  it('always shows all seven days, open or not', () => {
    render(<Harness initial={[WEEKDAY]} />)

    for (const name of ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday']) {
      expect(screen.getByRole('checkbox', { name })).toBeInTheDocument()
    }
  })

  it('says how many days a week the clinic is open', () => {
    render(<Harness initial={[WEEKDAY, { day: 'tuesday', opens: '08:00', closes: '17:00' }]} />)
    expect(screen.getByText('Open 2 days a week.')).toBeInTheDocument()
  })

  it('tells you what to do when nothing is open yet', () => {
    render(<Harness />)
    expect(screen.getByText(/Closed every day/)).toBeInTheDocument()
  })

  // The old editor defended against a duplicate day with a filtered dropdown.
  // Here the shape of the component makes one unrepresentable, so the property
  // is asserted structurally rather than through a validation message.
  it('cannot represent the same day twice', async () => {
    render(<Harness initial={[WEEKDAY]} />)
    await userEvent.click(screen.getByRole('checkbox', { name: 'Tuesday' }))
    await userEvent.click(screen.getByRole('checkbox', { name: 'Wednesday' }))

    const days = stored().map((entry) => entry.day)
    expect(new Set(days).size).toBe(days.length)
    expect(screen.getAllByRole('checkbox')).toHaveLength(7)
  })

  it('opens a day with the times the week already uses', async () => {
    render(<Harness initial={[WEEKDAY]} />)
    await userEvent.click(screen.getByRole('checkbox', { name: 'Saturday' }))

    const saturday = stored().find((entry) => entry.day === 'saturday')
    expect(saturday).toEqual({ day: 'saturday', opens: '07:30', closes: '18:00' })
  })

  it('falls back to a sensible default for the first day opened', async () => {
    render(<Harness />)
    await userEvent.click(screen.getByRole('checkbox', { name: 'Monday' }))

    expect(stored()).toEqual([{ day: 'monday', opens: '08:00', closes: '17:00' }])
  })

  it('closing a day removes it entirely rather than blanking its times', async () => {
    render(<Harness initial={[WEEKDAY, { day: 'tuesday', opens: '08:00', closes: '17:00' }]} />)
    await userEvent.click(screen.getByRole('checkbox', { name: 'Monday' }))

    expect(stored()).toEqual([{ day: 'tuesday', opens: '08:00', closes: '17:00' }])
    expect(screen.getByRole('checkbox', { name: 'Monday' })).not.toBeChecked()
  })

  // The API accepts any order, but a stored document a human reads should not
  // arrive shuffled by the order somebody happened to click.
  it('stores days in week order however they were switched on', async () => {
    render(<Harness />)
    await userEvent.click(screen.getByRole('checkbox', { name: 'Friday' }))
    await userEvent.click(screen.getByRole('checkbox', { name: 'Tuesday' }))
    await userEvent.click(screen.getByRole('checkbox', { name: 'Sunday' }))

    expect(stored().map((entry) => entry.day)).toEqual(['tuesday', 'friday', 'sunday'])
  })

  it('each day exposes its own opens and closes to assistive technology', () => {
    render(<Harness initial={[WEEKDAY]} />)

    expect(screen.getByLabelText('Monday opens')).toHaveValue('07:30')
    expect(screen.getByLabelText('Monday closes')).toHaveValue('18:00')
  })

  it('editing one day leaves the others alone', async () => {
    render(<Harness initial={[WEEKDAY, { day: 'tuesday', opens: '08:00', closes: '17:00' }]} />)

    await userEvent.clear(screen.getByLabelText('Tuesday opens'))
    await userEvent.type(screen.getByLabelText('Tuesday opens'), '09:15')

    expect(stored().find((e) => e.day === 'tuesday')?.opens).toBe('09:15')
    expect(stored().find((e) => e.day === 'monday')).toEqual(WEEKDAY)
  })

  it('applies one day’s times across the week on request', async () => {
    render(
      <Harness
        initial={[
          WEEKDAY,
          { day: 'tuesday', opens: '09:00', closes: '15:00' },
          { day: 'wednesday', opens: '10:00', closes: '12:00' },
        ]}
      />,
    )

    await userEvent.click(screen.getByRole('button', { name: /Apply Monday times/ }))

    for (const entry of stored()) {
      expect(entry.opens).toBe('07:30')
      expect(entry.closes).toBe('18:00')
    }
  })

  it('offers no copy action when only one day is open', () => {
    render(<Harness initial={[WEEKDAY]} />)
    expect(screen.queryByRole('button', { name: /Apply/ })).not.toBeInTheDocument()
  })

  it('puts a field error on the day it belongs to', () => {
    render(
      <WeekHours
        hours={[WEEKDAY, { day: 'tuesday', opens: '18:00', closes: '09:00' }]}
        onChange={() => {}}
        errors={{ 'hours/1/closes': 'must be after opens' }}
      />,
    )

    const tuesday = screen.getByRole('checkbox', { name: 'Tuesday' }).closest('li')!
    expect(within(tuesday).getByRole('alert')).toHaveTextContent('must be after opens')
    expect(screen.getByLabelText('Tuesday closes')).toHaveAttribute('aria-invalid', 'true')

    const monday = screen.getByRole('checkbox', { name: 'Monday' }).closest('li')!
    expect(within(monday).queryByRole('alert')).not.toBeInTheDocument()
  })

  it('reports an error against the whole collection when the API sends one', () => {
    render(
      <WeekHours
        hours={[WEEKDAY]}
        onChange={() => {}}
        errors={{ hours: 'must contain at most 7 entries, one per day of the week' }}
      />,
    )

    expect(screen.getByRole('alert')).toHaveTextContent('at most 7 entries')
  })

  it('disables every control while a save is in flight', () => {
    render(<WeekHours hours={[WEEKDAY]} onChange={() => {}} errors={{}} disabled />)

    expect(screen.getByRole('checkbox', { name: 'Monday' })).toBeDisabled()
    expect(screen.getByLabelText('Monday opens')).toBeDisabled()
  })
})
