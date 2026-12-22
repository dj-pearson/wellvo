import { render, screen } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, it, expect } from 'vitest'
import Privacy from '../pages/Privacy'

const repo = join(__dirname, '..', '..', '..')
const read = (path: string) => readFileSync(join(repo, path), 'utf8')

/** The policy has to name whoever the server really hands emails to. */
describe('Privacy policy, email', () => {
  it('names the provider in the code and what it receives', () => {
    expect(read('edge-functions/shared/email.ts')).toContain('https://api.resend.com')
    render(
      <HelmetProvider>
        <MemoryRouter>
          <Privacy />
        </MemoryRouter>
      </HelmetProvider>,
    )
    const entry = screen.getByText('Resend (email)').closest('li')!.textContent!
    expect(entry).toContain('confirmed email address')
    expect(entry).toContain('names the person it is about and says what happened')
    expect(entry).toMatch(/invite link\s+and setup code/)
    expect(screen.getByText(/Alert emails are sent only to members who turn them on/)).toBeInTheDocument()
  })

  it('states the retention the database job has', () => {
    expect(read('supabase/migrations/00062_email_alerts.sql')).toContain("INTERVAL '90 days'")
    render(
      <HelmetProvider>
        <MemoryRouter>
          <Privacy />
        </MemoryRouter>
      </HelmetProvider>,
    )
    expect(screen.getByText('Records of alert and setup emails we sent you:').closest('li')!.textContent).toContain('90 days')
  })

  it('is matched by the compliance audit', () => {
    expect(read('docs/COMPLIANCE_AUDIT.md')).toMatch(/Email provider: Resend[\s\S]*What it receives/)
  })
})
