import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, it, expect } from 'vitest'
import Support from '../pages/Support'

/** Google Play and the App Store both send people here to learn how to delete an account. */
describe('Support page, deleting an account', () => {
  it('says where the option is for owners, for Android receivers and for everyone else', () => {
    render(
      <HelmetProvider>
        <MemoryRouter>
          <Support />
        </MemoryRouter>
      </HelmetProvider>,
    )
    const answer = screen.getByText('How do I delete my account and data?').parentElement!.querySelector('p')!.textContent!
    expect(answer).toContain('Go to Settings in the app and select "Delete Account."')
    expect(answer).toMatch(/Android, open the three-dot menu .* choose "Delete account\."/)
    expect(answer).toContain('email privacy@dailyok.net')
  })

  it('uses the label the Android menu has', () => {
    const app = join(__dirname, '..', '..', '..', 'android', 'app', 'src', 'main')
    const home = readFileSync(join(app, 'java/net/dailyok/android/ui/screens/receiver/ReceiverHomeScreen.kt'), 'utf8')
    const strings = readFileSync(join(app, 'res/values/strings.xml'), 'utf8')
    expect(home).toMatch(/DropdownMenuItem\(\s*text = \{ Text\(stringResource\(R\.string\.delete_account_title\)\) \}/)
    expect(strings).toContain('<string name="delete_account_title">Delete account</string>')
  })
})
