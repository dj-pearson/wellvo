/** The words of a setup reminder (TOP-013). No I/O, so it can be unit-tested. */

import type { EmailContent } from "./email-delivery.ts";
import { buildInviteLink, buildInviteMessage } from "./invite-message.ts";
import { sanitizeDisplayName } from "./validation.ts";

export interface NudgedInvite {
  receiver_name: string | null;
  owner_name: string | null;
  token: string;
  /** Null only on an invite from before 00016. */
  pairing_code: string | null;
}

function receiverName(invite: NudgedInvite): string {
  return sanitizeDisplayName(invite.receiver_name ?? "", 60) || "Your family member";
}

function link(invite: NudgedInvite): string {
  return invite.pairing_code
    ? buildInviteLink(invite.token, invite.pairing_code)
    : `https://dailyok.net/invite/${invite.token}`;
}

/**
 * Android's Family tab does not list open invites, so "invite them again" is all
 * that every installed app can do. At 72 hours the link has not worked twice, so
 * offer the code to read out.
 */
export function ownerPush(invite: NudgedInvite, stage: 24 | 72): { title: string; body: string } {
  const name = receiverName(invite);
  const title = `${name} hasn't set up Daily OK yet`;
  return stage === 72 && invite.pairing_code
    ? {
      title,
      body: `A call may help. Get the app open on their phone together, then read out this setup code: ${invite.pairing_code}`,
    }
    : { title, body: "Your invite still works. Ask them to open your text, or invite them again from the Family tab." };
}

/** Says no date and nothing else that a retry would word differently. */
export function ownerEmail(invite: NudgedInvite, stage: 24 | 72): EmailContent {
  const name = receiverName(invite);
  const url = link(invite);
  const offerCode = stage === 72 && invite.pairing_code;
  const toSend = invite.pairing_code
    ? buildInviteMessage(name, url, invite.pairing_code).split(/\n+/)
    : [url];
  return {
    subject: `${name} hasn't set up Daily OK yet`,
    paragraphs: [
      `${name} hasn't joined yet, so there are no check-ins to watch for. ` +
      "Your invite still works, and will for another 7 days.",
      ...(offerCode
        ? [
          `A call may help. Get the app open on their phone together, then read out this setup code: ${invite.pairing_code}`,
          "Or text this to them again:",
        ]
        : ["Text this to them again, from your own phone:"]),
      ...toSend,
      "If they have already decided against it, you can ignore this. " +
      "On an iPhone you can also cancel the invite in the app, under Family.",
    ],
  };
}

/** Letters, spaces, hyphens, apostrophes and "St. John": nothing that can hold a link. */
const PLAIN_NAME = /^\p{L}[\p{L}\p{M}' -]*(\.( [\p{L}\p{M}' -]*)?)?$/u;

/**
 * The one text we send ourselves. It goes out from our number, so the name the
 * owner typed is used only when it cannot carry a link or an essay.
 */
export function receiverText(invite: NudgedInvite): string {
  const owner = sanitizeDisplayName(invite.owner_name ?? "", 100);
  // "User" is what an account without a name is called (00001).
  const from = owner.length <= 40 && PLAIN_NAME.test(owner) && owner !== "User" ? owner : "Someone in your family";
  const code = invite.pairing_code ? ` Setup code: ${invite.pairing_code}.` : "";
  return `Daily OK: ${from} invited you to a once-a-day check-in. Set it up here: ${link(invite)}${code} ` +
    "We won't text you about this again. Reply STOP to opt out.";
}
