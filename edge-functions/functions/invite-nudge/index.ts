/**
 * POST /invite-nudge: one setup reminder about an invite nobody used (TOP-013).
 *
 * Called by the hourly job of migration 00063, through the dispatch outbox: a 503
 * is retried, a 2xx or 4xx is final. start_invite_nudge() decides whether it may
 * still go out, so a retry after the person joined, or after 9pm, sends nothing.
 *
 * The answer and the logs never hold the link or the code: pg_net keeps answers.
 */

import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { pushToDevices } from "../../shared/alert-fanout.ts";
import { sendPushNotification } from "../../shared/apns.ts";
import { sendFCMNotification } from "../../shared/fcm.ts";
import { deactivatePushToken } from "../../shared/push-tokens.ts";
import { sendTrackedEmail } from "../../shared/email-delivery.ts";
import { sendSMS, TWILIO_OPTED_OUT } from "../../shared/sms.ts";
import { logError, logInfo, logWarn } from "../../shared/logger.ts";
import { isValidUUID } from "../../shared/validation.ts";
import { ownerEmail, ownerPush, receiverText } from "../../shared/invite-nudge-copy.ts";
import type { NudgedInvite } from "../../shared/invite-nudge-copy.ts";

const PATH = "/invite-nudge";

/** What start_invite_nudge() answers when there is something to send. */
interface Nudge extends NudgedInvite {
  owner_id: string;
  phone: string | null;
  push_sent: boolean;
  text_id: string | null;
}

/** What one channel did. "retry" is worth another attempt of the whole request. */
type Outcome = "sent" | "none" | "failed" | "retry";

export async function handleInviteNudge(req: Request, _auth: AuthResult): Promise<Response> {
  const body = await req.json().catch(() => null);
  const inviteId = body?.invite_id;
  const stage = body?.stage;
  if (typeof inviteId !== "string" || !isValidUUID(inviteId) || ![24, 48, 72].includes(stage)) {
    return json({ error: "invite_id and a stage of 24, 48 or 72 are required" }, 400);
  }

  // The person invited has not agreed to texts from us. See
  // coolify/README-DEPLOYMENT.md for what must be true before this goes on.
  if (stage === 48 && Deno.env.get("INVITE_REMINDER_SMS_ENABLED")?.trim() !== "true") {
    return json({ sent: false, reason: "texts_off" });
  }

  const { data, error } = await supabaseAdmin.rpc("start_invite_nudge", {
    p_invite_id: inviteId,
    p_stage: stage,
  });
  if (error || !data) {
    logError("Could not start an invite nudge", error?.message ?? "no answer", { path: PATH, invite_id: inviteId, stage });
    return json({ error: "Could not read the invite" }, 503);
  }
  if (!data.send) {
    logInfo("Invite nudge not sent", { path: PATH, invite_id: inviteId, stage, reason: data.reason });
    return json({ sent: false, reason: data.reason });
  }
  return stage === 48 ? await textReceiver(data) : await tellOwner(data, inviteId, stage);
}

async function tellOwner(nudge: Nudge, inviteId: string, stage: 24 | 72): Promise<Response> {
  const [push, email] = await Promise.all([
    nudge.push_sent ? "sent" as const : pushOwner(nudge, inviteId, stage),
    emailOwner(nudge, inviteId, stage),
  ]);
  const fields = { path: PATH, invite_id: inviteId, stage, push, email };
  if (push === "retry" || email === "retry") {
    logWarn("Invite nudge will be retried", fields);
    return json({ error: "Not delivered yet", push, email }, 503);
  }
  logInfo("Invite nudge handled", fields);
  return json({ sent: push === "sent" || email === "sent", push, email });
}

async function pushOwner(nudge: Nudge, inviteId: string, stage: 24 | 72): Promise<Outcome> {
  const { data: tokens, error } = await supabaseAdmin
    .from("push_tokens")
    .select("token, platform")
    .eq("user_id", nudge.owner_id)
    .eq("is_active", true);
  if (error) return "retry";
  if (!tokens?.length) return "none";

  const { title, body } = ownerPush(nudge, stage);
  const { failure } = await pushToDevices(
    tokens,
    (t) =>
      t.platform === "android"
        ? sendFCMNotification(t.token, { title, body, data: { type: "invite_nudge" } })
        : sendPushNotification(
          t.token,
          { aps: { alert: { title, body }, sound: "default", "interruption-level": "active" }, type: "invite_nudge" },
          { collapseId: `invite-nudge-${inviteId}` },
        ),
    (t) => deactivatePushToken(t, nudge.owner_id),
  );
  if (failure) return failure.retryable ? "retry" : "failed";

  const { error: markError } = await supabaseAdmin
    .from("invite_nudges")
    .update({ push_sent_at: new Date().toISOString() })
    .eq("invite_id", inviteId)
    .eq("stage", stage);
  // A retry would push again, so it is worth knowing about.
  if (markError) logWarn("Could not record a nudge's push", { path: PATH, invite_id: inviteId, error: markError.message });
  return "sent";
}

async function emailOwner(nudge: Nudge, inviteId: string, stage: 24 | 72): Promise<Outcome> {
  try {
    const result = await sendTrackedEmail({
      userId: nudge.owner_id,
      category: "lifecycle",
      kind: "invite_nudge",
      dedupeKey: `invite_nudge/${inviteId}/${stage}`,
      compose: () => Promise.resolve(ownerEmail(nudge, stage)),
    });
    if (!result) return "none";
    if (result.success) return "sent";
    return result.final ? "failed" : "retry";
  } catch (error) {
    logError("Invite nudge email failed", error, { path: PATH, invite_id: inviteId, stage });
    return "retry";
  }
}

/** Always final: start_invite_nudge() lets each number through once, ever. */
async function textReceiver(nudge: Nudge): Promise<Response> {
  const result = await sendSMS(nudge.phone ?? "", receiverText(nudge));
  const outcome = result.success ? "sent" : result.code === TWILIO_OPTED_OUT ? "opted_out" : "failed";
  // Not Twilio's message: it can quote the number.
  const fields = { path: PATH, text_id: nudge.text_id, outcome, twilio_code: result.code };
  if (outcome === "failed") logWarn("Setup reminder text not sent", fields);
  else logInfo("Setup reminder text handled", fields);

  const { error } = await supabaseAdmin
    .from("invite_reminder_texts")
    .update({ outcome })
    .eq("id", nudge.text_id);
  if (error) logWarn("Could not record a reminder text", { ...fields, error: error.message });
  return json({ sent: result.success, reason: outcome });
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
