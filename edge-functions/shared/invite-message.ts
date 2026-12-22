/**
 * The invite link and text an owner sends. Kept free of the
 * Supabase client so it can be unit-tested.
 */

/** `for=alerts` only picks the words on the invite page. The apps ignore it. */
export function buildInviteLink(token: string, pairingCode: string, role?: "viewer"): string {
  return `https://dailyok.net/invite/${token}?code=${pairingCode}${role === "viewer" ? "&for=alerts" : ""}`;
}

/**
 * The text the owner sends. Works for every receiver: the link opens the app
 * (or the invite page, which routes to the right store); signing in with the
 * invited number connects them automatically; and the code covers an iPad, a
 * different number, or Apple / email sign-in.
 */
export function buildInviteMessage(name: string, inviteLink: string, pairingCode: string): string {
  return `Hi ${name}! I'd like to check in with you each day using Daily OK — ` +
    `you just tap "I'm OK" once a day.\n\n` +
    `1. Get the app: ${inviteLink}\n` +
    `2. Sign in with this phone number and we're connected.\n\n` +
    `Using a different phone, an iPad, or no phone number? Enter this setup code in the app: ${pairingCode}`;
}

/**
 * The text for someone who is alerted when a check-in is missed. `solo`: about the
 * sender's own check-ins.
 */
export function buildViewerInviteMessage(name: string, inviteLink: string, pairingCode: string, solo: boolean): string {
  const why = solo
    ? "I check in once a day with Daily OK. I'd like you to be alerted if I ever miss it."
    : "My family uses Daily OK for a daily check-in. I'd like you to be alerted if one is missed.";
  return `Hi ${name}! ${why}\n\n` +
    `1. Get the app, or update it if you have it: ${inviteLink}\n` +
    `2. Sign in with this phone number and we're connected. Allow notifications so the alert reaches you.\n\n` +
    `Using a different phone, an iPad, or no phone number? Enter this setup code in the app: ${pairingCode}`;
}
