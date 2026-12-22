/**
 * The Google Play link on the invite page.
 *
 * Off until VITE_ANDROID_APP_URL is set at build time, so the site never
 * offers an Android app before the listing is public. The rest of the site
 * still says iPhone only (src/test/copyFacts.test.ts), and so does the invite
 * page itself while the variable is unset.
 */

const PACKAGE_NAME = 'net.dailyok.android'

/** Must equal REFERRER_KEY in android/.../util/InviteToken.kt. */
const REFERRER_KEY = 'invite_token'

export const PLAY_BUTTON_LABEL = 'Get it on Google Play'

/**
 * The listing from VITE_ANDROID_APP_URL, or null when it is unset or is
 * anything but our app's Play page. The invite token goes to this address, so
 * a mistyped value turns the button off instead of being trusted.
 */
export function playListingUrl(configured: string | undefined): URL | null {
  let url: URL
  try {
    url = new URL((configured ?? '').trim())
  } catch {
    return null
  }
  if (url.origin !== 'https://play.google.com' || url.pathname !== '/store/apps/details') return null
  if (url.searchParams.get('id') !== PACKAGE_NAME) return null
  // Only an invite may fill this in; see playInviteUrl.
  url.searchParams.delete('referrer')
  url.hash = ''
  return url
}

/**
 * The Play link for one invite, or null when there is no listing to link to.
 * Play hands `referrer` to the app after install, and the app reads the token
 * from it (android/RELEASE.md, "The invite link that goes through Play"):
 *
 *   ...details?id=net.dailyok.android&referrer=invite_token%3D<token>
 *
 * `token` must come from readInvite(), which only passes hex.
 */
export function playInviteUrl(configured: string | undefined, token: string | null): string | null {
  const url = playListingUrl(configured)
  if (!url) return null
  if (token) url.searchParams.set('referrer', `${REFERRER_KEY}=${token}`)
  return url.href
}
