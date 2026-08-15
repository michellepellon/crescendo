// ABOUTME: Vitest environment setup: jest-dom matchers and the browser APIs jsdom lacks.
// ABOUTME: The shims exist because Radix uses real pointer and layout APIs jsdom does not implement.

import '@testing-library/jest-dom/vitest'
import { afterEach, vi } from 'vitest'
import { cleanup } from '@testing-library/react'
import { clearAllDrafts } from '../app/drafts'

afterEach(() => {
  cleanup()
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  // Parked form input lives for the tab's lifetime, which in a test run means
  // it would leak from one test into the next.
  clearAllDrafts()
  localStorage.clear()
  document.documentElement.removeAttribute('data-theme')
})

// Radix measures its triggers to size and place a popover. jsdom reports nothing,
// which is fine as long as the API exists to be called.
if (!('ResizeObserver' in globalThis)) {
  class ResizeObserverShim {
    observe(): void {}
    unobserve(): void {}
    disconnect(): void {}
  }
  Object.defineProperty(globalThis, 'ResizeObserver', { value: ResizeObserverShim, writable: true })
}

if (!('DOMRect' in globalThis)) {
  Object.defineProperty(globalThis, 'DOMRect', {
    writable: true,
    value: class DOMRectShim {
      constructor(
        public x = 0,
        public y = 0,
        public width = 0,
        public height = 0,
      ) {}
      get top() {
        return this.y
      }
      get left() {
        return this.x
      }
      get right() {
        return this.x + this.width
      }
      get bottom() {
        return this.y + this.height
      }
    },
  })
}

// Pointer capture is how Radix tracks a drag off a trigger. jsdom has no
// pointer events at all, so the three methods are stubbed rather than emulated.
for (const method of ['hasPointerCapture', 'setPointerCapture', 'releasePointerCapture'] as const) {
  if (!(method in Element.prototype)) {
    Object.defineProperty(Element.prototype, method, {
      writable: true,
      value: method === 'hasPointerCapture' ? () => false : () => undefined,
    })
  }
}

if (!Element.prototype.scrollIntoView) {
  Object.defineProperty(Element.prototype, 'scrollIntoView', {
    writable: true,
    value: () => undefined,
  })
}

if (!('matchMedia' in window)) {
  Object.defineProperty(window, 'matchMedia', {
    writable: true,
    value: (query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener: () => undefined,
      removeEventListener: () => undefined,
      addListener: () => undefined,
      removeListener: () => undefined,
      dispatchEvent: () => false,
    }),
  })
}

// Idempotency keys come from the Web Crypto API, which jsdom ships only partially.
if (!globalThis.crypto?.randomUUID) {
  let counter = 0
  Object.defineProperty(globalThis, 'crypto', {
    writable: true,
    value: {
      ...globalThis.crypto,
      randomUUID: () =>
        `00000000-0000-4000-8000-${String(++counter).padStart(12, '0')}` as `${string}-${string}-${string}-${string}-${string}`,
    },
  })
}
