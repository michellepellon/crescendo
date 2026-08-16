// ABOUTME: Typed calls for the clinic endpoints, built on the shared api client.
// ABOUTME: Every write carries the concurrency header the API requires.

import { api, newIdempotencyKey } from './api'
import type { Page, Versioned } from './api'
import type { Clinic, ClinicStatus, ClinicWrite, Placement } from './types'

export interface ClinicQuery {
  status?: string
  /**
   * An org unit id. The server reads it as a subtree, so an area returns the
   * clinics in every market beneath it -- which is the only useful reading,
   * since no clinic hangs off an area directly.
   */
  orgUnit?: string
  limit?: number
}

/** Builds the first page URL. Later pages come from the Link header, never from here. */
export function clinicsPath(query: ClinicQuery = {}): string {
  const params = new URLSearchParams()
  if (query.status) params.set('status', query.status)
  if (query.orgUnit) params.set('org_unit', query.orgUnit)
  if (query.limit) params.set('limit', String(query.limit))
  const search = params.toString()
  return search ? `/v1/clinics?${search}` : '/v1/clinics'
}

export function listClinics(path: string, signal?: AbortSignal): Promise<Page<Clinic>> {
  return api.page<Clinic>(path, signal)
}

export async function listClinicStatuses(signal?: AbortSignal): Promise<ClinicStatus[]> {
  const response = await api.get<{ data: ClinicStatus[] }>('/v1/clinic-statuses', signal)
  return response.data.data
}

export function getClinic(id: string, signal?: AbortSignal): Promise<Versioned<Clinic>> {
  return api.get<Clinic>(`/v1/clinics/${encodeURIComponent(id)}`, signal)
}

/**
 * The key is minted by the caller and held across retries, so a create that
 * times out and is tried again returns the original clinic instead of a second
 * one. Minting it inside this function would defeat the entire mechanism.
 */
export function createClinic(body: ClinicWrite, idempotencyKey: string): Promise<Versioned<Clinic>> {
  return api.post<Clinic>('/v1/clinics', body, { idempotencyKey })
}

export { newIdempotencyKey }

/**
 * A merge patch: only the changed members travel. Arrays replace wholesale, so a
 * changed opening time sends the whole week.
 */
export function updateClinic(
  id: string,
  changes: Partial<ClinicWrite>,
  etag: string,
): Promise<Versioned<Clinic>> {
  return api.patch<Clinic>(`/v1/clinics/${encodeURIComponent(id)}`, changes, etag)
}

export function deleteClinic(id: string, etag: string): Promise<unknown> {
  return api.delete(`/v1/clinics/${encodeURIComponent(id)}`, etag)
}

/**
 * The only writer of a clinic's org_unit_id, and the same call whether the
 * clinic is being placed for the first time or moved between units: the first
 * simply has no previous placement to close. PUT and PATCH refuse the field
 * outright, which is why there is no version of this that looks like an edit.
 *
 * There is no idempotency key: If-Match already makes a retry safe, because the
 * version the first attempt consumed no longer matches.
 */
export function moveClinic(
  id: string,
  body: { org_unit_id: string; effective_from?: string },
  etag: string,
): Promise<Versioned<Clinic>> {
  return api.postConditional<Clinic>(`/v1/clinics/${encodeURIComponent(id)}/move`, body, etag)
}

/** Where the clinic has sat, oldest first. `org_unit_id` answers where it sits now. */
export async function listClinicPlacements(
  id: string,
  options: { includeSuperseded?: boolean } = {},
  signal?: AbortSignal,
): Promise<Placement[]> {
  const suffix = options.includeSuperseded ? '?include_superseded=true' : ''
  const response = await api.get<{ data: Placement[] }>(
    `/v1/clinics/${encodeURIComponent(id)}/placements${suffix}`,
    signal,
  )
  return response.data.data
}

/** Reference data ordered the way an administrator arranged it, retired codes dropped. */
export function activeStatuses(statuses: ClinicStatus[]): ClinicStatus[] {
  return statuses
    .filter((status) => status.retired_at === null)
    .sort((a, b) => a.display_order - b.display_order)
}

export function findStatus(statuses: ClinicStatus[], code: string): ClinicStatus | undefined {
  return statuses.find((status) => status.code === code)
}
