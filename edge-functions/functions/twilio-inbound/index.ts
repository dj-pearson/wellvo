/**
 * Texts from people who check in by text (TOP-015). Twilio calls this for every text
 * to our number; its signature is the only credential.
 *
 * A check-in or a call for help goes through handleProcessCheckinResponse, the same
 * function the apps call, so windows, late answers, urgent alerts and retries follow
 * one set of rules.
 *
 * Answers go out through the API, not in the response: Twilio stops listening after
 * 15 seconds, and alerting a family can take longer. 200 means the text is dealt with.
 * 503 means it is not, and that delivering it again would be right.
 */

import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { logError, logWarn } from "../../shared/logger.ts";
import { normalizePhone, sendSMS } from "../../shared/sms.ts";
import { classifyText } from "../../shared/sms-keywords.ts";
import type { TextKind } from "../../shared/sms-keywords.ts";
import * as copy from "../../shared/sms-copy.ts";
import { isSignedByTwilio } from "../../shared/twilio-signature.ts";
import { OCCURRED_AT_MAX_SKEW_MS } from "../../shared/checkin-time.ts";
import { answeredSlot } from "../../shared/text-slot.ts";
import type { OpenRequest, TextSchedule } from "../../shared/text-slot.ts";
import { tellOwner } from "../../shared/text-owner-notice.ts";
import type { OwnerNotice } from "../../shared/text-owner-notice.ts";
import { handleProcessCheckinResponse } from "../process-checkin-response/index.ts";

const PATH = "/twilio-inbound";
/** Before the second attempt at an alert that reached nobody. */
const URGENT_RETRY_MS = 2_000;

interface Family extends TextSchedule {
  consent_id: string;
  /** "ended": they have moved to the app and are still in the family. */
  status: "pending" | "active" | "stopped" | "ended";
  family_id: string;
  user_id: string | null;
  name: string;
  owner_id: string;
  owner_name: string | null;
  asked_time: string;
  consent_sent_at: string | null;
  open_requests: OpenRequest[];
}

interface Context {
  opted_out: boolean;
  recent_unclear: number;
  /** Newest consent request first. */
  families: Family[];
}

interface Incoming {
  phone: string;
  body: string;
  kind: TextKind;
  context: Context;
  /** Set on a repeated delivery: when the text first got here. */
  receivedAt: Date | null;
}

function twiml(status = 200): Response {
  return new Response('<?xml version="1.0" encoding="UTF-8"?><Response></Response>', {
    status,
    headers: { "Content-Type": "text/xml" },
  });
}

async function rpc<T>(name: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await supabaseAdmin.rpc(name, args);
  if (error) throw new Error(`${name}: ${error.message}`);
  return data as T;
}

export async function handleTwilioInbound(req: Request, _auth?: AuthResult): Promise<Response> {
  const form = new URLSearchParams(await req.text());
  const url = Deno.env.get("TWILIO_INBOUND_URL")?.trim() || "https://functions.dailyok.net/twilio-inbound";
  const token = Deno.env.get("TWILIO_AUTH_TOKEN") ?? "";
  if (!(await isSignedByTwilio(token, url, form, req.headers.get("X-Twilio-Signature")))) {
    logWarn("Refused a text without a valid Twilio signature", { path: PATH });
    return new Response(JSON.stringify({ error: "Forbidden" }), {
      status: 403,
      headers: { "Content-Type": "application/json" },
    });
  }

  const phone = normalizePhone(form.get("From") ?? "");
  const sid = form.get("MessageSid") ?? "";
  if (!phone || !sid) return twiml();
  const body = form.get("Body") ?? "";
  let kind = classifyText(body, form.get("OptOutType"));

  const calling = kind === "help" || kind === "call_me";
  const readContext = () => rpc<Context>("text_context", { p_phone: phone });
  let claimed = false;
  let done = false;
  try {
    let context: Context;
    try {
      context = await readContext();
    } catch (error) {
      if (!calling) throw error;
      await new Promise((resolve) => setTimeout(resolve, URGENT_RETRY_MS));
      try {
        context = await readContext();
      } catch (again) {
        // We cannot tell who this is. Better an answer to a stranger than silence to
        // someone who believes that help is on its way.
        await reply(phone, copy.helpNotReached("your family"));
        throw again;
      }
    }
    // Twilio takes the single word YES after STOP as START, and lets texts through
    // again. A longer yes does not count for Twilio, so not for us either.
    if (kind === "yes" && context.opted_out && /^\W*yes\W*$/i.test(body)) kind = "start";
    // A number we do not know gets no answer. Its STOP counts all the same: it may
    // belong to someone who gets alerts.
    if (context.families.length === 0 && kind !== "stop" && kind !== "start") return twiml();

    const claim = await rpc<{ state: string; received_at?: string }>("claim_sms_inbound", {
      p_sid: sid,
      p_phone: phone,
      p_kind: kind,
    }).catch((error) => {
      if (!calling) throw error;
      logError("Could not record a call for help, handling it anyway", error, { path: PATH });
      return { state: "unrecorded", received_at: undefined };
    });
    if (claim.state === "duplicate") return twiml();
    // For a call for help the other attempt may have died with a restart, and Twilio
    // will not deliver it a third time. The urgent path does not alert twice.
    if (claim.state === "busy" && !calling) return twiml(503);
    claimed = claim.state !== "unrecorded";
    const receivedAt = claim.state === "retry" && claim.received_at ? new Date(claim.received_at) : null;
    done = await act({ phone, body, kind, context, receivedAt });
  } catch (error) {
    logError("Could not handle a text", error, { path: PATH, kind });
  }
  if (claimed) {
    const { error } = await supabaseAdmin
      .from("sms_inbound")
      .update({ status: done ? "done" : "failed", updated_at: new Date().toISOString() })
      .eq("message_sid", sid);
    if (error) logWarn("Could not record a text as handled", { path: PATH, error: error.message });
  }
  return twiml(done ? 200 : 503);
}

/** False when delivering the text again could still change something. */
async function act(incoming: Incoming): Promise<boolean> {
  const { kind, phone, context } = incoming;
  const members = context.families.filter((f) => f.user_id && f.status !== "pending");
  const active = members.filter((f) => f.status !== "stopped");
  const pending = context.families.filter((f) => f.status === "pending");

  switch (kind) {
    case "stop":
      await stop(phone);
      return true;
    case "start":
      await start(phone, active.filter((f) => f.status === "active"), pending);
      return true;
    case "help":
    case "call_me":
      // STOP ended the texts, not the family: someone who stopped and now asks for
      // help is still in it.
      if (members.length > 0) await urgent(incoming, members, kind === "help" ? "need_help" : "call_me");
      else if (pending.length > 0) await reply(phone, copy.helpBeforeConsent(pending[0].owner_name));
      return true;
  }
  if (context.opted_out) return true;

  // A YES or NO answers whatever we asked last.
  const asked = pending.find((f) => answersConsent(f, active));
  if (kind === "yes" || kind === "ok") {
    const open = active.filter((f) => f.open_requests.length > 0);
    const answering = open.length > 0 || (kind === "yes" && asked) ? open : active;
    if (answering.length > 0 && !(await checkIn(incoming, answering))) return false;
    if (kind === "yes" && asked) return await acceptConsent(incoming, asked, pending);
    if (kind === "yes" && pending.length > 0) await askAgain(phone, pending[0]);
    if (answering.length > 0) return true;
  }
  if (kind === "no" && asked) {
    await decline(phone, asked);
    return true;
  }

  // Once an hour, so that an automatic reply cannot keep the two of us going.
  if (context.recent_unclear === 0 || kind === "ok") {
    await reply(phone, active.length > 0 ? copy.unclearReply() : copy.unclearConsentReply(pending[0]?.owner_name));
  }
  return true;
}

function answersConsent(consent: Family, active: Family[]): boolean {
  if (!consent.consent_sent_at) return false;
  const askedAt = Date.parse(consent.consent_sent_at);
  return !active.some((f) => f.open_requests.some((r) => Date.parse(r.created_at) > askedAt));
}

async function reply(phone: string, text: string): Promise<void> {
  const sent = await sendSMS(phone, text);
  if (!sent.success) logWarn("Could not answer a text", { path: PATH, error: sent.error });
}

/** The app's own request, on their behalf: the signature vouches for the number. */
async function processResponse(
  incoming: Incoming,
  family: Family,
  responseType: "ok" | "need_help" | "call_me",
): Promise<{ status: number; alerted?: boolean }> {
  const at = incoming.receivedAt ?? new Date();
  // On a repeated delivery, only what had been asked when the text first came in.
  const open = family.open_requests.filter((r) =>
    !incoming.receivedAt || Date.parse(r.created_at) <= at.getTime() + OCCURRED_AT_MAX_SKEW_MS
  );
  const slotKey = answeredSlot(open, family, at);
  try {
    const res = await handleProcessCheckinResponse(
      new Request("http://localhost/process-checkin-response", {
        method: "POST",
        body: JSON.stringify({
          receiver_id: family.user_id,
          family_id: family.family_id,
          // Not a value of its own: installed Android apps cannot read a source they
          // do not know, and would show their owner no check-ins at all.
          source: "notification",
          response_type: responseType,
          ...(slotKey ? { slot_key: slotKey } : {}),
          // As an app sends for a check-in it could not deliver at once.
          ...(incoming.receivedAt ? { occurred_at: incoming.receivedAt.toISOString() } : {}),
        }),
      }),
      { authenticated: true, isServiceRole: true },
    );
    const body = await res.json();
    return { status: res.status, alerted: body.alerted };
  } catch (error) {
    logError("Text check-in failed", error, { path: PATH, userId: family.user_id ?? undefined });
    return { status: 500 };
  }
}

async function checkIn(incoming: Incoming, families: Family[]): Promise<boolean> {
  const results = await Promise.all(families.map((f) => processResponse(incoming, f, "ok")));
  // No answer until all of it is stored. If it never is, the reminder follows.
  if (results.some((r) => r.status >= 500)) return false;
  const seenBy = families.filter((_, i) => results[i].status === 200);
  if (seenBy.length > 0) {
    await reply(incoming.phone, copy.checkedInReply(copy.listNames(seenBy.map((f) => f.owner_name))));
  }
  return true;
}

/**
 * What the apps do for Need Help (TOP-001): try again when nobody was reached, and
 * then say so and tell them to call.
 */
async function urgent(incoming: Incoming, families: Family[], type: "need_help" | "call_me"): Promise<void> {
  const reached = new Set<Family>();
  for (let attempt = 0; attempt < 2 && reached.size < families.length; attempt++) {
    if (attempt > 0) await new Promise((resolve) => setTimeout(resolve, URGENT_RETRY_MS));
    await Promise.all(families.filter((f) => !reached.has(f)).map(async (f) => {
      const { status, alerted } = await processResponse(incoming, f, type);
      if (status === 200 && alerted) reached.add(f);
    }));
  }
  const names = (list: Family[]) => copy.listNames(list.map((f) => f.owner_name));
  if (reached.size === 0) {
    logError("A call for help by text reached nobody", null, { path: PATH, families: families.length });
    await reply(incoming.phone, copy.helpNotReached(names(families)));
    return;
  }
  const told = names(families.filter((f) => reached.has(f)));
  await reply(incoming.phone, type === "need_help" ? copy.helpReached(told) : copy.callReached(told));
}

async function stop(phone: string): Promise<void> {
  const families = await rpc<OwnerNotice[]>("record_sms_opt_out", { p_phone: phone });
  // Twilio confirms a STOP itself, and refuses anything we would add.
  await Promise.all(families.map((f) => tellOwner("stopped", f)));
}

async function start(phone: string, active: Family[], pending: Family[]): Promise<void> {
  const resumed = await rpc<OwnerNotice[]>("record_sms_opt_in", { p_phone: phone });
  await Promise.all(resumed.map((f) => tellOwner("resumed", f)));
  const owners = [...resumed.filter((f) => f.checkins_on !== false), ...active].map((f) => f.owner_name);
  if (owners.length > 0) await reply(phone, copy.resumedReply(copy.listNames(owners)));
  else if (resumed.length > 0) await reply(phone, copy.resumedButOffReply(copy.listNames(resumed.map((f) => f.owner_name))));
  else if (pending.length > 0) await askAgain(phone, pending[0]);
}

async function accountFor(phone: string, family: Family): Promise<string> {
  const find = () => rpc<string | null>("account_for_phone", { p_phone: phone });
  const existing = await find();
  if (existing) return existing;
  // Not confirmed: that is for a sign-in code to do, and only then can it be used to
  // sign in. created_for lets the nightly purge and the timezone rule recognise it.
  const { data, error } = await supabaseAdmin.auth.admin.createUser({
    phone,
    phone_confirm: false,
    user_metadata: { display_name: family.name },
    app_metadata: { created_for: "text_checkins" },
  });
  if (data?.user) return data.user.id;
  // Two YES at once: the other one made it.
  const other = await find();
  if (other) return other;
  throw new Error(`could not create an account: ${error?.message}`);
}

async function acceptConsent(incoming: Incoming, consent: Family, pending: Family[]): Promise<boolean> {
  const { phone } = incoming;
  const userId = await accountFor(phone, consent);
  const { status } = await rpc<{ status: string }>("accept_text_consent", {
    p_consent_id: consent.consent_id,
    p_user_id: userId,
    p_reply: incoming.body,
  });
  const notice = { ...consent, user_id: userId };
  if (status === "joined") {
    await reply(phone, copy.welcomeReply(consent.owner_name, consent.asked_time));
    await tellOwner("agreed", notice);
  } else if (status === "limit_reached") {
    await reply(phone, copy.noRoomReply(consent.owner_name));
    await tellOwner("no_room", { ...notice, user_id: null });
  } else {
    logWarn("A YES could not be used", { path: PATH, status });
  }
  const next = pending.find((f) => f !== consent);
  if (next) await askAgain(phone, next);
  return true;
}

/** They answered something else since: ask again, so that the next YES is about this. */
async function askAgain(phone: string, consent: Family): Promise<void> {
  const text = copy.buildConsentText(consent.owner_name, consent.asked_time);
  const sent = await sendSMS(phone, text);
  if (!sent.success) return;
  const { error } = await supabaseAdmin
    .from("sms_consents")
    .update({ consent_text: text, consent_sent_at: new Date().toISOString() })
    .eq("id", consent.consent_id)
    .eq("status", "pending");
  if (error) logWarn("Could not record a consent text", { path: PATH, error: error.message });
}

async function decline(phone: string, consent: Family): Promise<void> {
  const { error } = await supabaseAdmin
    .from("sms_consents")
    .update({ status: "declined", updated_at: new Date().toISOString() })
    .eq("id", consent.consent_id)
    .eq("status", "pending");
  if (error) throw new Error(error.message);
  await reply(phone, copy.declinedReply());
  await tellOwner("declined", { ...consent, user_id: null });
}
