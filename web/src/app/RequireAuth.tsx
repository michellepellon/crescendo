// ABOUTME: Gate for every screen that needs a session, and the route back afterwards.
// ABOUTME: Remembers where someone was going so signing in resumes rather than restarts.

import { Navigate, useLocation } from 'react-router-dom'
import type { ReactNode } from 'react'
import { useAuth } from './AuthProvider'
import { Skeleton, SkeletonRegion } from '../components/Skeleton/Skeleton'

export function RequireAuth({ children }: { children: ReactNode }) {
  const { status } = useAuth()
  const location = useLocation()

  if (status === 'checking') {
    // The cookie check is one request. Showing the frame of the page rather than
    // a blank screen means nothing jumps when it lands.
    return (
      <SkeletonRegion label="Checking your session">
        <div className="skeleton-stack">
          <Skeleton width="14rem" height="1.75rem" />
          <Skeleton width="100%" height="12rem" radius="container" />
        </div>
      </SkeletonRegion>
    )
  }

  if (status === 'signed-out') {
    return <Navigate to="/sign-in" replace state={{ from: location.pathname + location.search }} />
  }

  return <>{children}</>
}
