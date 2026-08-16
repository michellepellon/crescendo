// ABOUTME: Display formatting for the values the API stores in canonical form.
// ABOUTME: Formatting is one-way; forms edit the canonical value, never the pretty one.

import type { Clinic, DayOfWeek } from './types'

const DAY_LABELS: Record<DayOfWeek, string> = {
  monday: 'Monday',
  tuesday: 'Tuesday',
  wednesday: 'Wednesday',
  thursday: 'Thursday',
  friday: 'Friday',
  saturday: 'Saturday',
  sunday: 'Sunday',
}

export function dayLabel(day: DayOfWeek): string {
  return DAY_LABELS[day] ?? day
}

/**
 * E.164 is what the API stores and what a dialer needs. A North American number
 * is spaced for reading; anything else is left alone rather than guessed at,
 * because inventing grouping for an unfamiliar country code makes it harder to
 * read, not easier.
 */
export function formatPhone(value: string | null): string {
  if (!value) return ''
  const northAmerican = /^\+1(\d{3})(\d{3})(\d{4})$/.exec(value)
  if (northAmerican) {
    return `+1 ${northAmerican[1]} ${northAmerican[2]} ${northAmerican[3]}`
  }
  return value
}

/** A calendar date carries no time zone, so it is split rather than parsed as an instant. */
export function formatDate(value: string | null): string {
  if (!value) return ''
  const parts = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value)
  if (!parts) return value
  const year = Number(parts[1])
  const month = Number(parts[2])
  const day = Number(parts[3])
  const date = new Date(Date.UTC(year, month - 1, day))
  return date.toLocaleDateString(undefined, {
    year: 'numeric',
    month: 'short',
    day: 'numeric',
    timeZone: 'UTC',
  })
}

/** An audit timestamp is an instant, so it is shown in the reader's own zone. */
export function formatTimestamp(value: string | null): string {
  if (!value) return ''
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return value
  return date.toLocaleString(undefined, {
    year: 'numeric',
    month: 'short',
    day: 'numeric',
    hour: 'numeric',
    minute: '2-digit',
  })
}

/**
 * An instant reduced to the reader's own calendar day. For a column where the
 * clock time is noise and the question being asked is "which of these changed
 * in June", the time of day is four extra characters that answer nothing.
 */
export function formatDay(value: string | null): string {
  if (!value) return ''
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return value
  return date.toLocaleDateString(undefined, { year: 'numeric', month: 'short', day: 'numeric' })
}

/** 24-hour storage, shown the way the local staff read a clock. */
export function formatTime(value: string): string {
  const parts = /^(\d{2}):(\d{2})$/.exec(value)
  if (!parts) return value
  const hour = Number(parts[1])
  const minute = Number(parts[2])
  const date = new Date(Date.UTC(2000, 0, 1, hour, minute))
  return date.toLocaleTimeString(undefined, {
    hour: 'numeric',
    minute: '2-digit',
    timeZone: 'UTC',
  })
}

export function shortLocation(clinic: Clinic): string {
  return [clinic.addr_locality, clinic.addr_region].filter(Boolean).join(', ')
}

export function addressLines(clinic: Clinic): string[] {
  const lines = [clinic.addr_line1]
  if (clinic.addr_line2) lines.push(clinic.addr_line2)
  lines.push(`${clinic.addr_locality}, ${clinic.addr_region} ${clinic.addr_postal_code}`.trim())
  if (clinic.addr_country && clinic.addr_country !== 'US') lines.push(clinic.addr_country)
  return lines
}

export function formatCapacity(value: number): string {
  return new Intl.NumberFormat().format(value)
}

/** The time zone the clinic keeps its own hours in, shown without the path separator. */
export function timeZoneLabel(value: string): string {
  return value.replace(/_/g, ' ')
}
