// ABOUTME: Shown for a URL inside the app that does not name a screen.
// ABOUTME: Offers the way back rather than leaving someone at a dead end.

import { useEffect } from 'react'
import { CompassIcon } from '@phosphor-icons/react'
import { EmptyState } from '../../components/EmptyState/EmptyState'
import { LinkButton } from '../../components/Button/Button'

export function NotFound() {
  useEffect(() => {
    document.title = 'Page not found - Crescendo'
  }, [])

  return (
    <EmptyState
      icon={CompassIcon}
      title="There is no page at this address"
      description="The link may be out of date, or the address may have a typo in it. The clinic list is the place to start."
      action={<LinkButton to="/clinics">Go to clinics</LinkButton>}
    />
  )
}
