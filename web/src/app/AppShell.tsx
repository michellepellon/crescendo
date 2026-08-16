// ABOUTME: The persistent frame: masthead, navigation, current user, sign out, theme.
// ABOUTME: Navigation never moves between screens, which is an accessibility feature here.

import { useState } from 'react'
import { NavLink, Outlet, useNavigate } from 'react-router-dom'
import * as DropdownMenu from '@radix-ui/react-dropdown-menu'
import { BuildingsIcon, CaretDownIcon, SignOutIcon, UserIcon } from '@phosphor-icons/react'
import { useAuth } from './AuthProvider'
import { can } from '../lib/types'
import { ThemeToggle } from '../components/ThemeToggle/ThemeToggle'
import { Callout } from '../components/Callout/Callout'
import './AppShell.css'

export function AppShell() {
  const { user, signOut } = useAuth()
  const navigate = useNavigate()
  const [signingOut, setSigningOut] = useState(false)

  async function handleSignOut() {
    setSigningOut(true)
    await signOut()
    navigate('/sign-in', { replace: true })
  }

  return (
    <div className="shell">
      <a className="skip-link" href="#main">
        Skip to main content
      </a>

      <header className="shell-header">
        <div className="shell-header-inner">
          <div className="shell-brand">
            <span className="shell-brand-mark" aria-hidden="true">
              <BuildingsIcon size={18} weight="bold" />
            </span>
            <span className="shell-brand-name">Crescendo</span>
          </div>

          <nav aria-label="Sections" className="shell-nav">
            <NavLink to="/clinics" className={navClass}>
              Clinics
            </NavLink>
            {/* Hidden rather than shown-and-refused. A section an account cannot
                open is not a section it should be invited into, and the route
                still explains itself if someone arrives by link. */}
            {can(user, 'can_read_org_units') ? (
              <NavLink to="/organization" className={navClass}>
                Organization
              </NavLink>
            ) : null}
          </nav>

          <div className="shell-header-tools">
            <ThemeToggle />

            {user ? (
              <DropdownMenu.Root>
                <DropdownMenu.Trigger className="shell-user-trigger">
                  <UserIcon size={16} weight="bold" aria-hidden="true" />
                  <span className="shell-user-name">{user.full_name}</span>
                  <CaretDownIcon size={14} weight="bold" aria-hidden="true" />
                </DropdownMenu.Trigger>

                <DropdownMenu.Portal>
                  <DropdownMenu.Content align="end" sideOffset={6} className="menu-content">
                    <div className="menu-label">
                      <span className="shell-user-email">{user.email}</span>
                      <span className="shell-user-role">{user.role_label}</span>
                    </div>
                    <DropdownMenu.Separator className="menu-separator" />
                    <DropdownMenu.Item className="menu-item" onSelect={handleSignOut}>
                      <SignOutIcon size={16} weight="bold" aria-hidden="true" />
                      <span>{signingOut ? 'Signing out' : 'Sign out'}</span>
                    </DropdownMenu.Item>
                  </DropdownMenu.Content>
                </DropdownMenu.Portal>
              </DropdownMenu.Root>
            ) : null}
          </div>
        </div>
      </header>

      <main id="main" className="shell-main" tabIndex={-1}>
        {user?.must_change_password ? (
          <div className="shell-notice">
            <Callout tone="warning" title="Your password needs changing">
              Your account is flagged for a password change. Ask an administrator to reset it for
              you; there is no self-service change in Crescendo yet.
            </Callout>
          </div>
        ) : null}

        <Outlet />
      </main>
    </div>
  )
}

function navClass({ isActive }: { isActive: boolean }): string {
  return isActive ? 'shell-nav-link shell-nav-link-active' : 'shell-nav-link'
}
