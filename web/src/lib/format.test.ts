// ABOUTME: Unit tests for the display formatting, including the cases that bite.
// ABOUTME: A calendar date must not shift a day because the reader is west of UTC.

import { describe, expect, it } from 'vitest'
import { addressLines, formatDate, formatPhone, formatTime, shortLocation } from './format'
import { activeStatuses, clinicsPath, findStatus } from './clinics'
import { HOUSTON_ID, makeClinic, STATUSES } from '../test/helpers'
import type { ClinicStatus } from './types'

describe('formatPhone', () => {
  it('groups a North American number for reading', () => {
    expect(formatPhone('+15125550101')).toBe('+1 512 555 0101')
  })

  it('leaves an unfamiliar country code alone rather than guessing its grouping', () => {
    expect(formatPhone('+442071838750')).toBe('+442071838750')
  })

  it('renders a missing number as nothing, not as the word null', () => {
    expect(formatPhone(null)).toBe('')
  })
})

describe('formatDate', () => {
  it('keeps the day the record says, with no time-zone drift', () => {
    // Parsed as an instant in a negative-offset zone this would read as the 3rd.
    expect(formatDate('2024-03-04')).toMatch(/Mar 4, 2024|4 Mar 2024/)
  })

  it('passes through anything that is not a calendar date', () => {
    expect(formatDate('not a date')).toBe('not a date')
  })
})

describe('formatTime', () => {
  it('turns stored 24-hour times into the reader clock', () => {
    expect(formatTime('17:30')).toMatch(/5:30|17:30/)
  })
})

describe('addresses', () => {
  it('builds the lines a letter would carry, dropping the empty ones', () => {
    const clinic = makeClinic({ addr_line2: null })
    expect(addressLines(clinic)).toEqual([
      '1900 Whitestone Boulevard',
      'Cedar Park, TX 78613',
    ])
  })

  it('names the country only when it is not the default', () => {
    expect(addressLines(makeClinic({ addr_country: 'CA' }))).toContain('CA')
    expect(addressLines(makeClinic({ addr_country: 'US' }))).not.toContain('US')
  })

  it('gives the list its short location', () => {
    expect(shortLocation(makeClinic())).toBe('Cedar Park, TX')
  })
})

describe('clinic query paths', () => {
  it('asks for everything when nothing is filtered', () => {
    expect(clinicsPath()).toBe('/v1/clinics')
  })

  it('carries the status filter as the API expects it', () => {
    expect(clinicsPath({ status: 'temporarily_closed' })).toBe(
      '/v1/clinics?status=temporarily_closed',
    )
  })

  it('carries the org unit filter under the name the API reads', () => {
    expect(clinicsPath({ orgUnit: HOUSTON_ID })).toBe(`/v1/clinics?org_unit=${HOUSTON_ID}`)
  })

  /*
   * Both filters at once is the ordinary case -- "the open clinics in this
   * area" -- and the API composes them, so nothing here has to choose one.
   */
  it('composes the two filters rather than letting one replace the other', () => {
    expect(clinicsPath({ status: 'open', orgUnit: HOUSTON_ID })).toBe(
      `/v1/clinics?status=open&org_unit=${HOUSTON_ID}`,
    )
  })
})

describe('status reference data', () => {
  it('keeps the order an administrator arranged, not the alphabet', () => {
    const shuffled = [...STATUSES].reverse()
    expect(activeStatuses(shuffled).map((status) => status.code)).toEqual([
      'planned',
      'open',
      'temporarily_closed',
      'closed',
    ])
  })

  it('drops a retired status so it cannot be newly assigned', () => {
    const retired: ClinicStatus = {
      ...(STATUSES[0] as ClinicStatus),
      code: 'pilot',
      retired_at: '2025-01-01T00:00:00Z',
    }
    expect(activeStatuses([...STATUSES, retired]).map((status) => status.code)).not.toContain(
      'pilot',
    )
  })

  it('returns nothing for a code the reference data does not describe', () => {
    expect(findStatus(STATUSES, 'relocating')).toBeUndefined()
  })
})
