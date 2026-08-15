// ABOUTME: Placeholder blocks shaped like the content they stand in for.
// ABOUTME: No spinner: the row heights are the point, so the page does not jump on arrival.

import type { ReactNode } from 'react'
import './Skeleton.css'

interface SkeletonProps {
  /** A CSS length or a token. Defaults to a line of body text. */
  width?: string
  height?: string
  radius?: 'control' | 'container' | 'pill'
}

export function Skeleton({ width = '100%', height = '1em', radius = 'control' }: SkeletonProps) {
  return (
    <span
      className="skeleton"
      style={{ width, height, borderRadius: `var(--radius-${radius})` }}
      aria-hidden="true"
    />
  )
}

/**
 * Wraps a loading region so assistive technology hears one sentence instead of
 * reading out a screenful of empty boxes.
 */
export function SkeletonRegion({
  label,
  children,
}: {
  label: string
  children: ReactNode
}) {
  return (
    <div aria-busy="true" aria-live="polite">
      <span className="visually-hidden">{label}</span>
      <div aria-hidden="true">{children}</div>
    </div>
  )
}
