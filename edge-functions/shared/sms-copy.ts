/**
 * The words of every text to someone who checks in by text (TOP-015). Pure.
 *
 * ASCII only: one character outside the GSM alphabet more than doubles the price of a
 * text. "Daily OK:" first, as the carriers want the sender named.
 */

import { sanitizeDisplayName } from "./validation.ts";

const SUPPORT = "dailyok.net/support";
const EMERGENCY = "call 911 or your local emergency number";

/**
 * A name someone else typed, going to a person who has not agreed to anything. One
 * that could carry a link, a phone number or a message is left out.
 */
export function nameForText(name: string | null | undefined, fallback: string): string {
  const clean = sanitizeDisplayName(name ?? "", 200).replace(/\s+/g, " ");
  const suspicious = clean.length > 40 || /[/@:]|www|https?|\.\S|\d{3,}/i.test(clean);
  return !clean || suspicious || clean === "User" ? fallback : clean;
}

const owner = (name: string | null | undefined) => nameForText(name, "Your family");
/** In the middle of a sentence. */
const ownerInline = (name: string | null | undefined) => nameForText(name, "your family");

export function listNames(names: (string | null | undefined)[]): string {
  const list = [...new Set(names.map(ownerInline))];
  return list.length < 2 ? list[0] ?? "your family" : `${list.slice(0, -1).join(", ")} and ${list.at(-1)}`;
}

/** "08:30" -> "8:30 AM" */
function clock(time: string): string {
  const [h, m] = time.split(":").map(Number);
  return `${h % 12 || 12}:${String(m).padStart(2, "0")} ${h < 12 ? "AM" : "PM"}`;
}

/** Who asks, what for, how often, what it costs, and how to say yes, no and stop. */
export function buildConsentText(ownerName: string | null | undefined, time: string): string {
  return `Daily OK: ${owner(ownerName)} would like to check on you by text every day around ${clock(time)}. ` +
    `Reply YES to agree or NO to decline. About 1-4 msgs/day. Msg & data rates may apply. ` +
    `Reply HELP for help, STOP to opt out. Terms: dailyok.net/terms`;
}

export function buildPromptText(ownerName: string | null | undefined, type: "scheduled" | "on_demand"): string {
  return type === "on_demand"
    ? `Daily OK: ${owner(ownerName)} is checking on you now. Reply OK if you're fine, or HELP if you need help. STOP to end.`
    : `Daily OK: Time for your check-in with ${ownerInline(ownerName)}. Reply OK if you're fine, or HELP if you need help. STOP to end.`;
}

export function buildReminderText(ownerName: string | null | undefined): string {
  return `Daily OK: We haven't heard from you yet. Reply OK so ${ownerInline(ownerName)} knows you're fine, ` +
    `or HELP if you need help. STOP to end.`;
}

export const checkedInReply = (names: string) => `Daily OK: Thank you! ${capital(names)} can see you're OK.`;

export const welcomeReply = (ownerName: string | null | undefined, time: string) =>
  `Daily OK: You're set. We'll text you every day around ${clock(time)}. Reply OK and ${ownerInline(ownerName)} ` +
  `will see you're fine. Reply HELP any time you need help. STOP to end.`;

export const resumedReply = (names: string) =>
  `Daily OK: Welcome back. Your daily check-ins with ${names} are on again. Reply HELP if you need help, STOP to end.`;

/** START lets texts through again, but the family had turned the check-ins off. */
export const resumedButOffReply = (names: string) =>
  `Daily OK: You can get our texts again. Your daily check-ins with ${names} are turned off at the moment. ` +
  `Reply HELP if you need help, STOP to end.`;

export const noRoomReply = (ownerName: string | null | undefined) =>
  `Daily OK: Thank you, but we can't start yet. Please ask ${ownerInline(ownerName)} to look in the Daily OK app.`;

export const declinedReply = () => "Daily OK: All right, we won't text you about this again.";

export const helpReached = (names: string) =>
  `Daily OK: We told ${names} that you need help. If this is an emergency, ${EMERGENCY} now.`;
export const callReached = (names: string) =>
  `Daily OK: We asked ${names} to call you. If this is an emergency, ${EMERGENCY} now.`;
export const helpNotReached = (names: string) =>
  `Daily OK: We could NOT reach ${names}. Please call them yourself. If this is an emergency, ${EMERGENCY} now.`;

/** HELP from someone who has not agreed yet: we have no family to alert for them. */
export const helpBeforeConsent = (ownerName: string | null | undefined) =>
  `Daily OK: ${owner(ownerName)} asked to check on you by text. Reply YES to agree or STOP to opt out. ` +
  `Support: ${SUPPORT}. We can't alert anyone yet: in an emergency ${EMERGENCY}.`;

export const unclearReply = () =>
  "Daily OK: Sorry, we can't read that. Reply OK if you're fine, or HELP and we'll tell your family right away.";
export const unclearConsentReply = (ownerName: string | null | undefined) =>
  `Daily OK: Reply YES if ${ownerInline(ownerName)} may check on you by text each day, or NO. STOP to opt out.`;

function capital(text: string): string {
  return text.charAt(0).toUpperCase() + text.slice(1);
}
