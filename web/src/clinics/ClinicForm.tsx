// ABOUTME: The clinic form, shared by the new-clinic and edit-clinic screens.
// ABOUTME: Server field errors land on the input they came from, and half-typed work survives a sign-out.

import { useEffect, useMemo, useRef, useState } from 'react'
import type { FormEvent, ReactNode } from 'react'
import { clearDraft, readDraft, saveDraft } from '../app/drafts'
import { activeStatuses, findStatus } from '../lib/clinics'
import type { Clinic, ClinicHours, ClinicStatus, ClinicWrite } from '../lib/types'
import { Button, LinkButton } from '../components/Button/Button'
import { WeekHours } from './WeekHours'
import { Callout } from '../components/Callout/Callout'
import { SelectField } from '../components/Field/SelectField'
import { TextField } from '../components/Field/TextField'
import './ClinicForm.css'

/*
 * Every control holds a string, including the numbers. Coercing on each
 * keystroke fights the person typing: it eats a leading minus sign, it turns a
 * half-typed "1." into 1, and it cannot represent "cleared". Conversion happens
 * once, on submit, where the failure has somewhere to be reported.
 */
export interface ClinicFormValues {
  name: string
  status: string
  npi: string
  cost_center: string
  capacity: string
  time_zone: string
  addr_line1: string
  addr_line2: string
  addr_locality: string
  addr_region: string
  addr_postal_code: string
  addr_country: string
  latitude: string
  longitude: string
  phone: string
  fax: string
  email: string
  hours: ClinicHours[]
  opened_on: string
  closed_on: string
}

export const EMPTY_CLINIC_FORM: ClinicFormValues = {
  name: '',
  status: '',
  npi: '',
  cost_center: '',
  capacity: '',
  time_zone: '',
  addr_line1: '',
  addr_line2: '',
  addr_locality: '',
  addr_region: '',
  addr_postal_code: '',
  addr_country: 'US',
  latitude: '',
  longitude: '',
  phone: '',
  fax: '',
  email: '',
  hours: [],
  opened_on: '',
  closed_on: '',
}

/** Fills the form from a saved record. Numbers become strings; nulls become empty. */
export function clinicToFormValues(clinic: Clinic): ClinicFormValues {
  return {
    name: clinic.name,
    status: clinic.status,
    npi: clinic.npi ?? '',
    cost_center: clinic.cost_center ?? '',
    capacity: String(clinic.capacity),
    time_zone: clinic.time_zone,
    addr_line1: clinic.addr_line1,
    addr_line2: clinic.addr_line2 ?? '',
    addr_locality: clinic.addr_locality,
    addr_region: clinic.addr_region,
    addr_postal_code: clinic.addr_postal_code,
    addr_country: clinic.addr_country,
    latitude: clinic.latitude === null ? '' : String(clinic.latitude),
    longitude: clinic.longitude === null ? '' : String(clinic.longitude),
    phone: clinic.phone,
    fax: clinic.fax ?? '',
    email: clinic.email ?? '',
    hours: clinic.hours.map((entry) => ({ ...entry })),
    opened_on: clinic.opened_on ?? '',
    closed_on: clinic.closed_on ?? '',
  }
}

/**
 * Only the members that actually changed. A merge patch that resent the whole
 * record would quietly stamp over a colleague's edit to a field this person
 * never looked at.
 */
export function changedMembers(
  before: ClinicWrite,
  after: ClinicWrite,
): Partial<ClinicWrite> {
  const changes: Record<string, unknown> = {}
  for (const key of Object.keys(after) as (keyof ClinicWrite)[]) {
    const left = before[key]
    const right = after[key]
    const same =
      key === 'hours' ? JSON.stringify(left) === JSON.stringify(right) : left === right
    if (!same) changes[key] = right
  }
  return changes as Partial<ClinicWrite>
}

export function toClinicWrite(values: ClinicFormValues): ClinicWrite {
  return {
    name: values.name.trim(),
    status: values.status,
    npi: blankToNull(values.npi),
    cost_center: blankToNull(values.cost_center),
    capacity: values.capacity.trim() === '' ? null : Number(values.capacity),
    time_zone: values.time_zone.trim(),
    addr_line1: values.addr_line1.trim(),
    addr_line2: blankToNull(values.addr_line2),
    addr_locality: values.addr_locality.trim(),
    addr_region: values.addr_region.trim(),
    addr_postal_code: values.addr_postal_code.trim(),
    addr_country: values.addr_country.trim().toUpperCase() || 'US',
    latitude: values.latitude.trim() === '' ? null : Number(values.latitude),
    longitude: values.longitude.trim() === '' ? null : Number(values.longitude),
    phone: values.phone.trim(),
    fax: blankToNull(values.fax),
    email: blankToNull(values.email),
    hours: values.hours,
    opened_on: blankToNull(values.opened_on),
    closed_on: blankToNull(values.closed_on),
  }
}

function blankToNull(value: string): string | null {
  const trimmed = value.trim()
  return trimmed === '' ? null : trimmed
}

interface ClinicFormProps {
  statuses: ClinicStatus[]
  initial: ClinicFormValues
  /** Distinguishes one form's parked work from another's. */
  draftKey: string
  submitLabel: string
  pendingLabel: string
  submitting: boolean
  /** Keyed by field name, exactly as ApiError.fieldErrors() returns them. */
  fieldErrors: Record<string, string>
  /** A whole-form problem: a conflict, a refusal, an unreachable server. */
  banner?: ReactNode
  cancelTo: string
  onSubmit: (values: ClinicFormValues) => void
}

export function ClinicForm({
  statuses,
  initial,
  draftKey,
  submitLabel,
  pendingLabel,
  submitting,
  fieldErrors,
  banner,
  cancelTo,
  onSubmit,
}: ClinicFormProps) {
  const [values, setValues] = useState<ClinicFormValues>(
    () => readDraft<ClinicFormValues>(draftKey) ?? initial,
  )
  const formRef = useRef<HTMLFormElement>(null)
  const dirtyRef = useRef(false)

  // Read by the unmount cleanup below, which must see the last values typed
  // rather than the ones captured when the effect was set up.
  const valuesRef = useRef(values)
  valuesRef.current = values

  /*
   * A session can lapse mid-form and the shell will route away. Parking the
   * values on the way out means signing back in returns someone to their own
   * typing rather than to a blank record.
   */
  useEffect(() => {
    const key = draftKey
    return () => {
      if (dirtyRef.current) saveDraft(key, valuesRef.current)
    }
  }, [draftKey])

  function set<K extends keyof ClinicFormValues>(key: K, value: ClinicFormValues[K]) {
    dirtyRef.current = true
    setValues((current) => ({ ...current, [key]: value }))
  }

  const options = useMemo(
    () =>
      activeStatuses(statuses).map((status) => ({
        value: status.code,
        label: status.label,
        description: status.description,
      })),
    [statuses],
  )

  const chosenStatus = findStatus(statuses, values.status)
  const needsOpenedOn = chosenStatus?.requires_open_date === true
  const needsClosedOn = chosenStatus?.requires_close_date === true

  const errorCount = Object.keys(fieldErrors).length

  // After a rejected save, put the caret on the first thing that needs fixing
  // rather than making someone hunt for it down a long form.
  useEffect(() => {
    if (errorCount === 0) return
    const firstInvalid = formRef.current?.querySelector<HTMLElement>('[aria-invalid="true"]')
    firstInvalid?.focus()
  }, [errorCount, fieldErrors])

  function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (submitting) return
    onSubmit(values)
  }

  return (
    <form ref={formRef} className="clinic-form" onSubmit={handleSubmit} noValidate>
      {banner ? <div className="clinic-form-banner">{banner}</div> : null}

      {errorCount > 0 ? (
        <div className="clinic-form-banner">
          <Callout
            tone="danger"
            title={
              errorCount === 1
                ? 'One field needs correcting before this can be saved'
                : `${errorCount} fields need correcting before this can be saved`
            }
            live
          >
            {fieldErrors[''] ? fieldErrors[''] : 'Each one is marked below with what to change.'}
          </Callout>
        </div>
      ) : null}

      <Section title="The clinic">
        <TextField
          label="Clinic name"
          required
          autoComplete="off"
          value={values.name}
          error={fieldErrors['name']}
          helper="How staff refer to this site day to day."
          onChange={(event) => set('name', event.target.value)}
        />

        <div className="field-row">
          <SelectField
            label="Status"
            required
            value={values.status}
            onValueChange={(value) => set('status', value)}
            options={options}
            error={fieldErrors['status']}
            helper="Drives the dates below and what the clinic list shows."
            placeholder="Choose a status"
          />

          <TextField
            label="Capacity"
            required
            inputMode="numeric"
            data
            value={values.capacity}
            error={fieldErrors['capacity']}
            helper="Whole number of clients this site can carry, 0 to 10000."
            onChange={(event) => set('capacity', event.target.value)}
          />
        </div>

        <div className="field-row">
          <TextField
            label="Opened on"
            type="date"
            required={needsOpenedOn}
            data
            value={values.opened_on}
            error={fieldErrors['opened_on']}
            helper={
              needsOpenedOn
                ? `Required while the status is ${chosenStatus?.label ?? values.status}.`
                : 'The day this site first served clients, if it has.'
            }
            onChange={(event) => set('opened_on', event.target.value)}
          />

          <TextField
            label="Closed on"
            type="date"
            required={needsClosedOn}
            data
            value={values.closed_on}
            error={fieldErrors['closed_on']}
            helper={
              needsClosedOn
                ? `Required while the status is ${chosenStatus?.label ?? values.status}. Cannot be before the opening date.`
                : 'Leave empty unless this site has closed for good.'
            }
            onChange={(event) => set('closed_on', event.target.value)}
          />
        </div>

        <TimeZoneField
          value={values.time_zone}
          error={fieldErrors['time_zone']}
          onChange={(value) => set('time_zone', value)}
        />
      </Section>

      <Section title="Address">
        <TextField
          label="Street address"
          required
          autoComplete="address-line1"
          value={values.addr_line1}
          error={fieldErrors['addr_line1']}
          onChange={(event) => set('addr_line1', event.target.value)}
        />

        <TextField
          label="Suite, unit or floor"
          autoComplete="address-line2"
          value={values.addr_line2}
          error={fieldErrors['addr_line2']}
          helper="Leave empty rather than typing a dash."
          onChange={(event) => set('addr_line2', event.target.value)}
        />

        <div className="field-row">
          <TextField
            label="City"
            required
            autoComplete="address-level2"
            value={values.addr_locality}
            error={fieldErrors['addr_locality']}
            onChange={(event) => set('addr_locality', event.target.value)}
          />

          <TextField
            label="State or region"
            required
            autoComplete="address-level1"
            value={values.addr_region}
            error={fieldErrors['addr_region']}
            onChange={(event) => set('addr_region', event.target.value)}
          />
        </div>

        <div className="field-row">
          <TextField
            label="Postal code"
            required
            data
            autoComplete="postal-code"
            value={values.addr_postal_code}
            error={fieldErrors['addr_postal_code']}
            helper="For a US address, five digits or ZIP+4."
            onChange={(event) => set('addr_postal_code', event.target.value)}
          />

          <TextField
            label="Country"
            data
            maxLength={2}
            autoComplete="country"
            value={values.addr_country}
            error={fieldErrors['addr_country']}
            helper="Two-letter country code, such as US or CA."
            onChange={(event) => set('addr_country', event.target.value.toUpperCase())}
          />
        </div>

        <div className="field-row">
          <TextField
            label="Latitude"
            data
            inputMode="decimal"
            value={values.latitude}
            error={fieldErrors['latitude']}
            helper="Optional, but give both coordinates or neither."
            onChange={(event) => set('latitude', event.target.value)}
          />

          <TextField
            label="Longitude"
            data
            inputMode="decimal"
            value={values.longitude}
            error={fieldErrors['longitude']}
            helper="Optional, but give both coordinates or neither."
            onChange={(event) => set('longitude', event.target.value)}
          />
        </div>
      </Section>

      <Section title="Contact">
        <div className="field-row">
          <TextField
            label="Phone"
            required
            type="tel"
            data
            value={values.phone}
            error={fieldErrors['phone']}
            helper="Country code first, digits only: +15125550101"
            onChange={(event) => set('phone', event.target.value)}
          />

          <TextField
            label="Fax"
            type="tel"
            data
            value={values.fax}
            error={fieldErrors['fax']}
            helper="Same format as the phone number."
            onChange={(event) => set('fax', event.target.value)}
          />
        </div>

        <TextField
          label="Email"
          type="email"
          value={values.email}
          error={fieldErrors['email']}
          helper="A shared inbox for the site, not a personal address."
          onChange={(event) => set('email', event.target.value)}
        />
      </Section>

      <Section title="Identifiers">
        <div className="field-row">
          <TextField
            label="NPI"
            data
            inputMode="numeric"
            maxLength={10}
            value={values.npi}
            error={fieldErrors['npi']}
            helper="Ten digits. Crescendo checks the final digit before saving."
            onChange={(event) => set('npi', event.target.value)}
          />

          <TextField
            label="Cost center"
            data
            value={values.cost_center}
            error={fieldErrors['cost_center']}
            helper="However your finance team codes this site."
            onChange={(event) => set('cost_center', event.target.value)}
          />
        </div>
      </Section>

      <Section
        title="Opening hours"
        description="Switch on the days this clinic opens. The bars share one scale, so the shape of the week reads at a glance."
      >
        <WeekHours
          hours={values.hours}
          onChange={(hours) => set('hours', hours)}
          errors={fieldErrors}
          disabled={submitting}
        />
      </Section>

      <div className="clinic-form-actions">
        <Button type="submit" variant="primary" pending={submitting} pendingLabel={pendingLabel}>
          {submitLabel}
        </Button>
        <LinkButton to={cancelTo}>Cancel</LinkButton>
      </div>
    </form>
  )
}

/** Clears any parked work for this form, once it has been saved for real. */
export function forgetDraft(draftKey: string): void {
  clearDraft(draftKey)
}

function Section({
  title,
  description,
  children,
}: {
  title: string
  description?: string
  children: ReactNode
}) {
  return (
    <section className="clinic-form-section">
      <div className="clinic-form-section-head">
        <h2 className="clinic-form-section-title">{title}</h2>
        {description ? <p className="clinic-form-note">{description}</p> : null}
      </div>
      <div className="clinic-form-section-body">{children}</div>
    </section>
  )
}

/**
 * The browser already knows every IANA zone name, so the list comes from there
 * rather than from a hand-kept array that goes stale. It is a datalist, not a
 * select: the field still accepts a zone the browser has not heard of.
 */
function TimeZoneField({
  value,
  error,
  onChange,
}: {
  value: string
  error: string | undefined
  onChange: (value: string) => void
}) {
  const zones = useMemo(readTimeZones, [])

  return (
    <>
      <TextField
        label="Time zone"
        required
        data
        list={zones.length > 0 ? 'clinic-time-zones' : undefined}
        value={value}
        error={error}
        helper="The zone this clinic keeps its own hours in, such as America/Chicago."
        onChange={(event) => onChange(event.target.value)}
      />
      {zones.length > 0 ? (
        <datalist id="clinic-time-zones">
          {zones.map((zone) => (
            <option key={zone} value={zone} />
          ))}
        </datalist>
      ) : null}
    </>
  )
}

function readTimeZones(): string[] {
  const supported = (
    Intl as unknown as { supportedValuesOf?: (key: string) => string[] }
  ).supportedValuesOf
  if (typeof supported !== 'function') return []
  try {
    return supported('timeZone')
  } catch {
    return []
  }
}
