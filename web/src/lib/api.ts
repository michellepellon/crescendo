// ABOUTME: The single HTTP client for the Crescendo API, including problem+json handling.
// ABOUTME: Carries no credentials of its own -- the session is an httpOnly cookie.

/*
 * There is deliberately no token in this file, no Authorization header, and
 * nothing read from localStorage. The session is an httpOnly cookie the browser
 * attaches automatically, which is the whole reason the app and the API share
 * an origin. If you find yourself adding a token here, something upstream has
 * gone wrong.
 */

/** RFC 9457 problem details. `type` is the stable identifier to branch on. */
export interface Problem {
  type: string
  title: string
  status: number
  detail?: string
  instance?: string
  /** Our documented extension: one entry per invalid field. */
  errors?: FieldError[]
  /** Present when the server capped the error list rather than sending all of it. */
  truncated?: boolean
  error_count?: number
}

export interface FieldError {
  /** RFC 6901 JSON Pointer into the request body, e.g. "/addr_postal_code". */
  pointer: string
  detail: string
}

/**
 * Thrown for every non-2xx response. Carries the parsed problem document so a
 * caller can map field errors onto form controls instead of showing a banner
 * that says "something went wrong".
 */
export class ApiError extends Error {
  readonly status: number
  readonly problem: Problem
  /** Present on 412/428, so a caller can tell a stale edit from a missing one. */
  readonly etag?: string

  constructor(problem: Problem, etag?: string) {
    super(problem.detail ?? problem.title)
    this.name = 'ApiError'
    this.status = problem.status
    this.problem = problem
    this.etag = etag
  }

  /** Field errors keyed by the field name, ready to hand to a form. */
  fieldErrors(): Record<string, string> {
    const result: Record<string, string> = {}
    for (const error of this.problem.errors ?? []) {
      // "/addr_postal_code" -> "addr_postal_code"; nested pointers keep their
      // path so a caller can still match on it.
      const field = error.pointer.replace(/^\//, '').replace(/~1/g, '/').replace(/~0/g, '~')
      if (!(field in result)) result[field] = error.detail
    }
    return result
  }

  get isUnauthenticated(): boolean {
    return this.status === 401
  }

  get isForbidden(): boolean {
    return this.status === 403
  }

  /** The optimistic-concurrency case: someone else changed this first. */
  get isStale(): boolean {
    return this.status === 412 || this.status === 428
  }
}

/** A resource plus the ETag needed to write to it. */
export interface Versioned<T> {
  data: T
  etag: string
}

export interface Page<T> {
  data: T[]
  /** Absolute URL of the next page, straight from the RFC 8288 Link header. */
  next?: string
}

type Listener = () => void

/*
 * A session can end while the app is open: the idle window lapses, an
 * administrator deactivates the account, someone signs out in another tab. Every
 * request can therefore come back 401, and every screen would otherwise need to
 * handle it. Instead the client raises one event and the app shell reacts once.
 */
const unauthenticatedListeners = new Set<Listener>()

export function onUnauthenticated(listener: Listener): () => void {
  unauthenticatedListeners.add(listener)
  return () => unauthenticatedListeners.delete(listener)
}

function notifyUnauthenticated(): void {
  for (const listener of unauthenticatedListeners) listener()
}

interface RequestOptions {
  method?: string
  body?: unknown
  /** Sent as If-Match. Required by the API on PUT, PATCH and DELETE. */
  etag?: string
  /** Overrides the request media type; PATCH uses merge-patch+json. */
  contentType?: string
  /** Lets a caller abort in a cleanup function. */
  signal?: AbortSignal
  idempotencyKey?: string
}

async function request<T>(path: string, options: RequestOptions = {}): Promise<Versioned<T>> {
  const headers: Record<string, string> = { Accept: 'application/json' }

  if (options.body !== undefined) {
    headers['Content-Type'] = options.contentType ?? 'application/json'
  }
  if (options.etag) headers['If-Match'] = options.etag
  if (options.idempotencyKey) headers['Idempotency-Key'] = options.idempotencyKey

  const response = await fetch(path, {
    method: options.method ?? 'GET',
    headers,
    // Same origin, so this is belt-and-braces, but explicit beats inherited
    // defaults when the thing being inherited is how credentials travel.
    credentials: 'same-origin',
    body: options.body === undefined ? undefined : JSON.stringify(options.body),
    signal: options.signal,
  })

  if (response.status === 204) {
    return { data: undefined as T, etag: '' }
  }

  if (!response.ok) {
    throw await toApiError(response)
  }

  return {
    data: (await response.json()) as T,
    etag: response.headers.get('ETag') ?? '',
  }
}

async function toApiError(response: Response): Promise<ApiError> {
  if (response.status === 401) notifyUnauthenticated()

  const problem = await parseProblem(response)
  return new ApiError(problem, response.headers.get('ETag') ?? undefined)
}

/*
 * The API answers every error as problem+json, but a proxy timing out or a
 * deploy mid-flight can still produce HTML or nothing at all. Synthesising a
 * problem document keeps every caller on one shape rather than making each one
 * defend against a parse failure.
 */
async function parseProblem(response: Response): Promise<Problem> {
  const contentType = response.headers.get('Content-Type') ?? ''
  if (contentType.includes('application/problem+json')) {
    try {
      return (await response.json()) as Problem
    } catch {
      // Fall through to the synthesised document below.
    }
  }

  return {
    type: 'about:blank',
    title: response.statusText || 'Request failed',
    status: response.status,
    detail:
      response.status >= 500
        ? 'The server could not complete this request. It has been logged.'
        : 'The request could not be completed.',
  }
}

/** Parses the RFC 8288 Link header for a given relation. */
function linkFor(header: string | null, relation: string): string | undefined {
  if (!header) return undefined
  // Match <uri>; rel="name". The URI cannot contain an unencoded > per RFC 3986,
  // which is what makes this safe without a full parser.
  const pattern = new RegExp(`<([^>]+)>\\s*;\\s*rel="${relation}"`)
  const uri = pattern.exec(header)?.[1]
  return uri === undefined ? undefined : sameOrigin(uri)
}

/*
 * The API's canonical identity is api.crescendoaba.com, so that is what it puts
 * in Location and Link headers, and that is correct for every consumer that
 * reaches it directly. This app is not one of them: it is served from www and
 * reaches the API through the same origin, precisely so the session cookie
 * needs neither CORS nor a domain wide enough for every subdomain to read.
 *
 * So absolute API URLs are reduced to their path here. Following one verbatim
 * would be a cross-origin request the browser blocks, and "fix it with CORS" is
 * the trade this architecture exists to avoid.
 *
 * A URL that is not the API's is returned untouched and will simply fail, which
 * is the right outcome for a redirect somewhere unexpected.
 */
export function sameOrigin(uri: string): string {
  try {
    const parsed = new URL(uri, window.location.origin)
    if (parsed.origin === window.location.origin) return parsed.pathname + parsed.search
    if (/^api\./.test(parsed.hostname)) return parsed.pathname + parsed.search
    return uri
  } catch {
    return uri
  }
}

async function requestPage<T>(path: string, signal?: AbortSignal): Promise<Page<T>> {
  const response = await fetch(path, {
    headers: { Accept: 'application/json' },
    credentials: 'same-origin',
    signal,
  })

  if (!response.ok) throw await toApiError(response)

  const body = (await response.json()) as { data: T[] }
  return {
    data: body.data,
    // Follow the server's next link rather than building cursors here. The
    // cursor is opaque on purpose; reconstructing it client-side would couple
    // the app to a pagination scheme it is not supposed to know.
    next: linkFor(response.headers.get('Link'), 'next'),
  }
}

export const api = {
  get: <T>(path: string, signal?: AbortSignal) => request<T>(path, { signal }),

  page: requestPage,

  post: <T>(path: string, body: unknown, options: { idempotencyKey?: string } = {}) =>
    request<T>(path, { method: 'POST', body, ...options }),

  put: <T>(path: string, body: unknown, etag: string) =>
    request<T>(path, { method: 'PUT', body, etag }),

  /**
   * A POST to an action sub-resource that changes a record which already exists,
   * such as moving an org unit. It is a POST because the change is not a field
   * edit, but it is still a write against a version someone read, so it carries
   * If-Match exactly as a PATCH would.
   */
  postConditional: <T>(path: string, body: unknown, etag: string) =>
    request<T>(path, { method: 'POST', body, etag }),

  /** RFC 7396 merge patch. A null value deletes the member; arrays replace whole. */
  patch: <T>(path: string, body: unknown, etag: string) =>
    request<T>(path, {
      method: 'PATCH',
      body,
      etag,
      contentType: 'application/merge-patch+json',
    }),

  delete: (path: string, etag: string) => request<void>(path, { method: 'DELETE', etag }),
}

/**
 * A fresh key per logical operation, so a retry after a timeout returns the
 * original response instead of creating a second record. Reusing one across
 * different payloads is what the server answers 422 for.
 */
export function newIdempotencyKey(): string {
  return crypto.randomUUID()
}
