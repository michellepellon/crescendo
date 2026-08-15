// ABOUTME: The opening-hours editor: seven days as a small multiple on one shared axis.
// ABOUTME: The week's shape is readable at a glance and a duplicate day is unrepresentable.

import { useId, useMemo } from 'react'
import { CopyIcon } from '@phosphor-icons/react'
import { Button } from '../components/Button/Button'
import { DAYS_OF_WEEK, type DayOfWeek, type ClinicHours } from '../lib/types'
import { dayLabel } from '../lib/format'
import './WeekHours.css'

/*
 * WHY THIS IS NOT A LIST OF ROWS YOU ADD TO
 *
 * The obvious editor is "add a row, pick a day, type two times, remove a row".
 * That version has to defend against a duplicate day, an absent day, and rows
 * arriving out of order, and it answers "when is this clinic open on Thursday?"
 * only by reading every row.
 *
 * Seven fixed rows delete all of that. A day cannot be duplicated because there
 * is one row per day; it cannot be missing because every day is present; order
 * is the week's order. Three classes of error stop being validated and start
 * being unrepresentable, which is the cheaper kind of correctness.
 *
 * The bars are the point. A week of hours is seven measurements on one scale, so
 * it is drawn as a small multiple: same axis, same origin, one row each. That
 * makes "Saturday is short" and "we open an hour late on Wednesday" things you
 * see rather than things you work out. The axis is derived from the data and
 * labelled at its ends, so there is no legend to consult and no wasted span.
 *
 * The bar carries aria-hidden. The times beside it are the accessible content,
 * and they are the same information; a screen reader gets the numbers directly
 * rather than a described picture of them.
 */

interface WeekHoursProps {
  hours: ClinicHours[]
  onChange: (hours: ClinicHours[]) => void
  /** Field errors keyed as the API points at them, e.g. "hours/2/closes". */
  errors: Record<string, string>
  disabled?: boolean
}

const DEFAULT_OPEN = '08:00'
const DEFAULT_CLOSE = '17:00'

/** Minutes since midnight, or null for anything not a well-formed HH:MM. */
function minutes(clock: string): number | null {
  const match = /^(\d{2}):(\d{2})$/.exec(clock)
  if (!match) return null
  const value = Number(match[1]) * 60 + Number(match[2])
  return value >= 0 && value <= 24 * 60 ? value : null
}

function clockLabel(clock: string): string {
  const total = minutes(clock)
  if (total === null) return clock
  const hour = Math.floor(total / 60)
  const minute = total % 60
  const suffix = hour < 12 ? 'am' : 'pm'
  const display = hour % 12 === 0 ? 12 : hour % 12
  return minute === 0 ? `${display}${suffix}` : `${display}:${String(minute).padStart(2, '0')}${suffix}`
}

/*
 * The axis spans the data rather than the clock. A fixed midnight-to-midnight
 * scale would spend two thirds of its width on hours no clinic is open, and the
 * differences between days -- the thing worth seeing -- would be squeezed into
 * the remainder.
 */
function axisFor(open: ClinicHours[]): { start: number; end: number } {
  const spans = open.flatMap((entry) => {
    const from = minutes(entry.opens)
    const to = minutes(entry.closes)
    return from !== null && to !== null && to > from ? [from, to] : []
  })

  if (spans.length === 0) {
    return { start: minutes(DEFAULT_OPEN)!, end: minutes(DEFAULT_CLOSE)! }
  }

  // Round outward to the hour so the end labels are round numbers, and keep a
  // floor on the span so a single short day does not magnify its own noise.
  const start = Math.floor(Math.min(...spans) / 60) * 60
  const end = Math.ceil(Math.max(...spans) / 60) * 60
  return end - start < 120 ? { start, end: start + 120 } : { start, end }
}

export function WeekHours({ hours, onChange, errors, disabled = false }: WeekHoursProps) {
  const groupId = useId()

  const byDay = useMemo(() => {
    const map = new Map<DayOfWeek, { entry: ClinicHours; index: number }>()
    hours.forEach((entry, index) => map.set(entry.day, { entry, index }))
    return map
  }, [hours])

  const axis = useMemo(() => axisFor(hours), [hours])
  const span = axis.end - axis.start

  // Ticks every three hours, direct-labelled above the bars. Enough to place a
  // bar, few enough that the labels do not become a second dataset.
  const ticks = useMemo(() => {
    const result: number[] = []
    const step = span > 8 * 60 ? 180 : 60
    for (let at = axis.start; at <= axis.end; at += step) result.push(at)
    return result
  }, [axis.start, axis.end, span])

  const openDays = DAYS_OF_WEEK.filter((day) => byDay.has(day))
  // Named once. It is the template for a newly-opened day and the source for
  // "apply to every open day", and both need it narrowed from possibly-absent.
  const firstOpenDay: DayOfWeek | undefined = openDays[0]

  function setDay(day: DayOfWeek, next: ClinicHours | null) {
    const without = hours.filter((entry) => entry.day !== day)
    const updated = next ? [...without, next] : without
    // Stored in week order. The API accepts any order, but a document a human
    // reads in a response body should not arrive shuffled.
    updated.sort((a, b) => DAYS_OF_WEEK.indexOf(a.day) - DAYS_OF_WEEK.indexOf(b.day))
    onChange(updated)
  }

  function toggle(day: DayOfWeek, open: boolean) {
    if (!open) return setDay(day, null)

    // A new day inherits the week's existing pattern rather than a fixed
    // default: a clinic that opens at 07:30 every day should not have to
    // correct 08:00 seven times.
    const template = firstOpenDay ? byDay.get(firstOpenDay)?.entry : undefined
    setDay(day, {
      day,
      opens: template?.opens ?? DEFAULT_OPEN,
      closes: template?.closes ?? DEFAULT_CLOSE,
    })
  }

  /** Applies one day's times to every other open day. */
  function copyAcross(from: DayOfWeek) {
    const source = byDay.get(from)
    if (!source) return
    onChange(
      hours.map((entry) => ({ ...entry, opens: source.entry.opens, closes: source.entry.closes })),
    )
  }

  const totalOpenDays = openDays.length

  return (
    <div className="week-hours" role="group" aria-labelledby={`${groupId}-caption`}>
      <p id={`${groupId}-caption`} className="week-hours-caption">
        {totalOpenDays === 0
          ? 'Closed every day. Switch on the days this clinic opens.'
          : `Open ${totalOpenDays} ${totalOpenDays === 1 ? 'day' : 'days'} a week.`}
      </p>

      {totalOpenDays > 0 ? (
        <div className="week-hours-axis" aria-hidden="true">
          {ticks.map((at) => (
            <span
              key={at}
              className="week-hours-tick"
              style={{ left: `${((at - axis.start) / span) * 100}%` }}
            >
              {clockLabel(`${String(Math.floor(at / 60)).padStart(2, '0')}:${String(at % 60).padStart(2, '0')}`)}
            </span>
          ))}
        </div>
      ) : null}

      <ul className="week-hours-days">
        {DAYS_OF_WEEK.map((day) => {
          const found = byDay.get(day)
          const open = found !== undefined
          const index = found?.index
          const opensError = index === undefined ? undefined : errors[`hours/${index}/opens`]
          const closesError = index === undefined ? undefined : errors[`hours/${index}/closes`]
          const rowError = opensError ?? closesError
          const from = found ? minutes(found.entry.opens) : null
          const to = found ? minutes(found.entry.closes) : null
          const drawable = from !== null && to !== null && to > from

          return (
            <li key={day} className={`week-hours-day${open ? ' is-open' : ''}`}>
              <label className="week-hours-toggle">
                <input
                  type="checkbox"
                  checked={open}
                  disabled={disabled}
                  onChange={(event) => toggle(day, event.target.checked)}
                />
                <span className="week-hours-day-name">{dayLabel(day)}</span>
              </label>

              {open && found ? (
                <>
                  <span className="week-hours-times">
                    <input
                      type="time"
                      className="week-hours-time data"
                      value={found.entry.opens}
                      disabled={disabled}
                      aria-label={`${dayLabel(day)} opens`}
                      aria-invalid={opensError ? true : undefined}
                      onChange={(event) =>
                        setDay(day, { ...found.entry, opens: event.target.value })
                      }
                    />
                    <span className="week-hours-to" aria-hidden="true">
                      to
                    </span>
                    <input
                      type="time"
                      className="week-hours-time data"
                      value={found.entry.closes}
                      disabled={disabled}
                      aria-label={`${dayLabel(day)} closes`}
                      aria-invalid={closesError ? true : undefined}
                      onChange={(event) =>
                        setDay(day, { ...found.entry, closes: event.target.value })
                      }
                    />
                  </span>

                  {/* Decorative: the times above carry the same information. */}
                  <span className="week-hours-track" aria-hidden="true">
                    {drawable ? (
                      <span
                        className="week-hours-bar"
                        style={{
                          left: `${((from - axis.start) / span) * 100}%`,
                          width: `${((to - from) / span) * 100}%`,
                        }}
                      />
                    ) : null}
                  </span>
                </>
              ) : (
                <span className="week-hours-closed">Closed</span>
              )}

              {rowError ? (
                <span className="week-hours-error" role="alert">
                  {rowError}
                </span>
              ) : null}
            </li>
          )
        })}
      </ul>

      {totalOpenDays > 1 && firstOpenDay ? (
        <div className="week-hours-actions">
          <Button
            size="small"
            icon={<CopyIcon size={14} weight="bold" />}
            disabled={disabled}
            onClick={() => copyAcross(firstOpenDay)}
          >
            Apply {dayLabel(firstOpenDay)} times to every open day
          </Button>
        </div>
      ) : null}

      {errors['hours'] ? (
        <p className="week-hours-error" role="alert">
          {errors['hours']}
        </p>
      ) : null}
    </div>
  )
}
