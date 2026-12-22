import { render, screen } from '@testing-library/react'
import { MemoryRouter, Route, Routes } from 'react-router-dom'
import { HelmetProvider } from 'react-helmet-async'
import { afterEach, describe, it, expect, vi } from 'vitest'
import Invite from '../pages/Invite'
import { APP_STORE_URL } from '../lib/appStore'
import { detectPlatform, readInvite } from '../lib/invite'
import { playListingUrl } from '../lib/playStore'
import { readFileSync } from 'fs'
import { join } from 'path'

const TOKEN = 'a'.repeat(64)

function renderAt(url: string) {
  return render(
    <HelmetProvider>
      <MemoryRouter initialEntries={[url]}>
        <Routes>
          <Route path="/invite" element={<Invite />} />
          <Route path="/invite/:token" element={<Invite />} />
        </Routes>
      </MemoryRouter>
    </HelmetProvider>,
  )
}

describe('Invite page', () => {
  it('shows the setup code and hands the token to the app', () => {
    renderAt(`/invite/${TOKEN}?code=123456`)
    expect(screen.getByText('123456')).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Open Daily OK' })).toHaveAttribute(
      'href',
      `dailyok://invite?token=${TOKEN}`,
    )
  })

  it('links the App Store and offers no Android store (iPhone only for now)', () => {
    renderAt(`/invite/${TOKEN}`)
    expect(screen.getByRole('link', { name: /App Store/ })).toHaveAttribute('href', APP_STORE_URL)
    expect(screen.queryByRole('link', { name: /Google Play/ })).not.toBeInTheDocument()
    expect(document.querySelector('a[href*="play.google.com"]')).toBeNull()
  })

  it('still recognises an Android visitor so the page can say so', () => {
    expect(detectPlatform('Mozilla/5.0 (Linux; Android 14; Pixel 8)')).toBe('android')
    expect(detectPlatform('Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)')).toBe('ios')
  })

  it('accepts the older /invite?token= form', () => {
    renderAt(`/invite?token=${TOKEN}`)
    expect(screen.getByRole('link', { name: 'Open Daily OK' })).toHaveAttribute(
      'href',
      `dailyok://invite?token=${TOKEN}`,
    )
  })

  it('never puts a malformed token or code on the page', () => {
    expect(readInvite('not-hex"><script>', '?code=12ab')).toEqual({ token: null, code: null, forAlerts: false })
    expect(readInvite(undefined, '?token=abc&code=1234567')).toEqual({ token: null, code: null, forAlerts: false })
  })

  it('tells someone invited to get alerts that they do not check in', () => {
    renderAt(`/invite/${TOKEN}?code=123456&for=alerts`)
    expect(screen.getByText(/alerted if a check-in is missed/)).toBeInTheDocument()
    expect(screen.queryByText(/I'm OK/)).not.toBeInTheDocument()
    expect(screen.getByText('123456')).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Open Daily OK' })).toHaveAttribute('href', `dailyok://invite?token=${TOKEN}`)
  })

  it('keeps the check-in wording for every other invite', () => {
    renderAt(`/invite/${TOKEN}?code=123456`)
    expect(screen.getByText("I'm OK")).toBeInTheDocument()
    expect(screen.queryByText(/alerted if/)).not.toBeInTheDocument()
  })

  it('is noindex', () => {
    renderAt(`/invite/${TOKEN}`)
    // react-helmet-async moves tags into the head asynchronously; the SEO
    // component renders the robots meta inline in tests.
    const robots = document.querySelector('meta[name="robots"]')
    expect(robots?.getAttribute('content')).toContain('noindex')
  })
})

const UA = {
  android: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 Chrome/131.0.0.0 Mobile Safari/537.36',
  iphone: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile Safari/604.1',
  desktop: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36',
}
const LISTING = 'https://play.google.com/store/apps/details?id=net.dailyok.android'
const GA_OFF = 'ga-disable-G-J2H67EW9JY'

function visit(ua: keyof typeof UA, listing: string | undefined, url = `/invite/${TOKEN}?code=123456`) {
  vi.stubEnv('VITE_ANDROID_APP_URL', listing)
  vi.spyOn(navigator, 'userAgent', 'get').mockReturnValue(UA[ua])
  return renderAt(url)
}
const playLink = () => screen.queryByRole('link', { name: 'Get it on Google Play' })
const appStoreLink = () => screen.queryByRole('link', { name: 'Get it on the App Store' })

describe('Invite page on Android', () => {
  afterEach(() => {
    vi.unstubAllEnvs()
    vi.restoreAllMocks()
  })

  it('sends the invite through Play in the exact form the app reads', () => {
    visit('android', LISTING)
    // Written out in full on purpose: installed apps parse this string.
    expect(playLink()?.getAttribute('href')).toBe(
      'https://play.google.com/store/apps/details?id=net.dailyok.android&referrer=invite_token%3D' + TOKEN,
    )
    expect(appStoreLink()).toBeNull()
    expect(screen.queryByText(/iPhone-only/)).toBeNull()
    expect(screen.getByText('123456')).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Open Daily OK' })).toHaveAttribute('href', `dailyok://invite?token=${TOKEN}`)
  })

  it('agrees with the Android parser and RELEASE.md about the format', () => {
    const android = join(__dirname, '..', '..', '..', 'android')
    const parser = readFileSync(join(android, 'app/src/main/java/net/dailyok/android/util/InviteToken.kt'), 'utf8')
    const release = readFileSync(join(android, 'RELEASE.md'), 'utf8')
    visit('android', LISTING)
    const href = playLink()!.getAttribute('href')!
    const key = parser.match(/const val REFERRER_KEY = "([^"]+)"/)?.[1]
    expect(new URL(href).searchParams.get('referrer')).toBe(`${key}=${TOKEN}`)
    expect(release.split('\n')).toContain(href.replace(TOKEN, '<token>'))
  })

  it.each([undefined, '', '  '])('says iPhone-only while the listing is unset (%j)', (unset) => {
    visit('android', unset)
    expect(playLink()).toBeNull()
    expect(document.querySelector('a[href*="play.google.com"]')).toBeNull()
    expect(appStoreLink()).toHaveAttribute('href', APP_STORE_URL)
    expect(screen.getByText(/iPhone-only for now/)).toBeInTheDocument()
  })

  it.each(['iphone', 'desktop'] as const)('leaves the page as it was for %s visitors', (ua) => {
    const { container, unmount } = visit(ua, undefined)
    const before = container.innerHTML
    unmount()
    expect(visit(ua, LISTING).container.innerHTML).toBe(before)
    expect(appStoreLink()).toHaveAttribute('href', APP_STORE_URL)
  })

  it.each([
    ['no token', '/invite'],
    ['no token but a code', '/invite?code=123456'],
    ['too short', '/invite/abc123'],
    ['too long', `/invite/${'a'.repeat(129)}`],
    ['an extra referrer parameter', `/invite/${TOKEN}%26invite_token%3D${'b'.repeat(64)}`],
    ['an extra link parameter', `/invite?token=${TOKEN}%26id%3Dcom.example.other`],
    ['a trailing newline', `/invite?token=${TOKEN}%0A`],
    ['markup', '/invite/%22%3E%3Cscript%3Ealert(1)%3C%2Fscript%3E'],
    ['another scheme', '/invite?token=javascript%3Aalert(1)'],
  ])('links the plain listing when the token is bad: %s', (_name, url) => {
    visit('android', LISTING, url)
    expect(playLink()?.getAttribute('href')).toBe(LISTING)
    expect(screen.queryByText(/your invite comes along/)).toBeNull()
    expect(screen.getByRole('link', { name: 'Open Daily OK' })).toHaveAttribute('href', 'dailyok://')
  })

  it.each([
    'net.dailyok.android',
    'http://play.google.com/store/apps/details?id=net.dailyok.android',
    'https://play.google.com.example.com/store/apps/details?id=net.dailyok.android',
    'https://play.google.com/store/apps/details?id=com.example.other',
    'https://play.google.com/apps/testing/net.dailyok.android',
    'javascript:alert(1)',
  ])('treats a listing that is not ours as unset: %s', (listing) => {
    expect(playListingUrl(listing)).toBeNull()
    visit('android', listing)
    expect(playLink()).toBeNull()
    expect(screen.getByText(/iPhone-only for now/)).toBeInTheDocument()
  })

  it('drops a referrer pasted into the setting', () => {
    expect(playListingUrl(`${LISTING}&referrer=invite_token%3D<token>`)?.href).toBe(LISTING)
  })

  it('turns Google Analytics off only while a link with the token is on screen', () => {
    const w = window as unknown as Record<string, unknown>
    const { unmount } = visit('android', LISTING)
    expect(w[GA_OFF]).toBe(true)
    unmount()
    expect(w[GA_OFF]).toBeUndefined()

    visit('android', LISTING, '/invite').unmount()
    visit('android', undefined)
    expect(w[GA_OFF]).toBeUndefined()
  })
})

describe('invite routing files', () => {
  const pub = join(__dirname, '..', '..', 'public')

  it('serves every /invite/<token> the invite page', () => {
    const redirects = readFileSync(join(pub, '_redirects'), 'utf8')
    expect(redirects).toMatch(/^\/invite\/\*\s+\/invite\/index\.html\s+200$/m)
  })

  it('associates invite paths with the iOS app', () => {
    const aasa = JSON.parse(readFileSync(join(pub, '.well-known', 'apple-app-site-association'), 'utf8'))
    const detail = aasa.applinks.details[0]
    expect(detail.appID.endsWith('.com.wellvo.ios')).toBe(true)
    expect(detail.paths).toEqual(expect.arrayContaining(['/invite', '/invite/*']))
  })

  it('associates the Android package for App Links', () => {
    const links = JSON.parse(readFileSync(join(pub, '.well-known', 'assetlinks.json'), 'utf8'))
    expect(links[0].target.package_name).toBe('net.dailyok.android')
  })
})
