// ABOUTME: Keeps half-finished form input alive across a navigation the user did not ask for.
// ABOUTME: Memory only, for the tab's lifetime; nothing about a clinic is written to disk.

/*
 * A session can lapse while someone is halfway through a clinic record. The
 * shell reacts by routing to sign-in, and without this the typing is gone. That
 * is the kind of loss people do not forgive software for, so a form parks its
 * work here on the way out and picks it up when it comes back.
 *
 * Deliberately not localStorage or sessionStorage: this is unsaved operational
 * data on what may be a shared clinic workstation, and it has no business
 * outliving the tab.
 */
const drafts = new Map<string, unknown>()

export function saveDraft(key: string, value: unknown): void {
  drafts.set(key, value)
}

export function readDraft<T>(key: string): T | undefined {
  return drafts.get(key) as T | undefined
}

export function clearDraft(key: string): void {
  drafts.delete(key)
}

export function clearAllDrafts(): void {
  drafts.clear()
}
