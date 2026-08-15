// ABOUTME: Light, dark or follow the system, chosen from a Radix menu.
// ABOUTME: The current choice is named in the button label, not implied by an icon alone.

import * as DropdownMenu from '@radix-ui/react-dropdown-menu'
import { CheckIcon, DesktopIcon, MoonIcon, SunIcon } from '@phosphor-icons/react'
import type { Icon } from '@phosphor-icons/react'
import { useTheme } from '../../app/ThemeProvider'
import type { ThemeChoice } from '../../app/ThemeProvider'
import './ThemeToggle.css'

interface Choice {
  value: ThemeChoice
  label: string
  Glyph: Icon
}

const FOLLOW_SYSTEM: Choice = { value: 'system', label: 'Match system', Glyph: DesktopIcon }

const CHOICES: Choice[] = [
  { value: 'light', label: 'Light', Glyph: SunIcon },
  { value: 'dark', label: 'Dark', Glyph: MoonIcon },
  FOLLOW_SYSTEM,
]

export function ThemeToggle() {
  const { choice, setChoice } = useTheme()
  const current = CHOICES.find((entry) => entry.value === choice) ?? FOLLOW_SYSTEM
  const CurrentGlyph = current.Glyph

  return (
    <DropdownMenu.Root>
      <DropdownMenu.Trigger className="theme-trigger">
        <CurrentGlyph size={16} weight="bold" aria-hidden="true" />
        <span className="theme-trigger-label">Theme: {current.label}</span>
      </DropdownMenu.Trigger>

      <DropdownMenu.Portal>
        <DropdownMenu.Content align="end" sideOffset={6} className="menu-content">
          <DropdownMenu.RadioGroup
            value={choice}
            onValueChange={(value) => setChoice(value as ThemeChoice)}
          >
            {CHOICES.map(({ value, label, Glyph }) => (
              <DropdownMenu.RadioItem key={value} value={value} className="menu-item">
                <span className="menu-item-check">
                  <DropdownMenu.ItemIndicator>
                    <CheckIcon size={14} weight="bold" aria-hidden="true" />
                  </DropdownMenu.ItemIndicator>
                </span>
                <Glyph size={16} weight="bold" aria-hidden="true" />
                <span>{label}</span>
              </DropdownMenu.RadioItem>
            ))}
          </DropdownMenu.RadioGroup>
        </DropdownMenu.Content>
      </DropdownMenu.Portal>
    </DropdownMenu.Root>
  )
}
