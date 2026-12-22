import { supabaseAdmin } from "../../shared/supabase.ts";
import { sendPushNotification, buildCheckinPayload } from "../../shared/apns.ts";
import { sendFCMNotification, buildFCMCheckinPayload } from "../../shared/fcm.ts";
import { logError } from "../../shared/logger.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { pushToDevices } from "../../shared/alert-fanout.ts";
import type { ChannelFailure } from "../../shared/alert-fanout.ts";
import { deactivatePushToken } from "../../shared/push-tokens.ts";
import { buildPromptLogRow } from "../../shared/escalation-outcome.ts";
import { checksInForSelf, countFriends } from "../../shared/solo-family.ts";
import { soloPromptBody } from "../../shared/solo-copy.ts";
import { sendTextPrompt, textChannelFor } from "../../shared/text-checkins.ts";

interface SendCheckinRequest {
  receiver_id: string;
  family_id: string;
  type: "scheduled" | "on_demand";
  is_retry?: boolean;
  notification_log_id?: string;
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

/** `.single()` reports "no row" as PGRST116; anything else is a real failure. */
function lookupFailed(error: { code?: string } | null): boolean {
  return error != null && error.code !== "PGRST116";
}

export async function handleSendCheckinNotification(req: Request, _auth: AuthResult): Promise<Response> {
  // This function is service-role-only (enforced by server.ts route config)
  const body: SendCheckinRequest = await req.json();
  const { receiver_id, family_id, is_retry, notification_log_id } = body;

  // Get the receiver's push tokens with platform info
  const { data: tokens, error: tokenError } = await supabaseAdmin
    .from("push_tokens")
    .select("token, platform")
    .eq("user_id", receiver_id)
    .eq("is_active", true);

  // A failed lookup is not "no devices". The dispatch outbox (migration 00056)
  // resends on a 5xx and gives up on a 404, so the two must not look alike.
  if (tokenError) {
    logError("Push token lookup failed", tokenError.message, {
      path: "/send-checkin-notification",
      userId: receiver_id,
    });
    return json({ error: "Could not look up push tokens" }, 503);
  }

  // Which request this prompt is for. A retry names its log row, and must not
  // go out for another request or for one that has been answered since.
  // slot_key comes along so the device can attribute an OFFLINE answer to the
  // right window (US-IOS138). Online answers don't need it (the server reads it
  // off the request), so it is only ever a hint, never authoritative.
  const retryLogId = is_retry ? notification_log_id : undefined;
  let request:
    | { id: string; slot_key: string | null; type?: SendCheckinRequest["type"]; requested_by?: string }
    | null;
  let requestError: { code?: string } | null;
  if (retryLogId) {
    const { data: logRow, error: logRowError } = await supabaseAdmin
      .from("notification_log")
      .select("checkin_request_id")
      .eq("id", retryLogId)
      .is("delivery_confirmed_at", null)
      .maybeSingle();
    request = null;
    requestError = logRowError;
    if (logRow?.checkin_request_id) {
      ({ data: request, error: requestError } = await supabaseAdmin
        .from("checkin_requests")
        .select("id, slot_key, type, requested_by")
        .eq("id", logRow.checkin_request_id)
        .eq("status", "pending")
        .maybeSingle());
    }
    if (!request && !lookupFailed(requestError)) {
      return json({ success: true, skipped: "nothing_to_retry" });
    }
  } else {
    ({ data: request, error: requestError } = await supabaseAdmin
      .from("checkin_requests")
      .select("id, slot_key, requested_by")
      .eq("receiver_id", receiver_id)
      .eq("family_id", family_id)
      .eq("status", "pending")
      .order("created_at", { ascending: false })
      .limit(1)
      .maybeSingle());
  }
  // Without the request the prompt's "I'm OK" button does nothing, and the
  // outcome could not be recorded against it.
  if (lookupFailed(requestError)) {
    logError("Check-in request lookup failed", null, {
      path: "/send-checkin-notification",
      userId: receiver_id,
    });
    return json({ error: "Could not look up the check-in request" }, 503);
  }

  const channel = await textChannelFor(receiver_id, family_id);
  if (channel === "unknown") return json({ error: "Could not look up how this person checks in" }, 503);
  if (channel !== "app") {
    // They answered while this was on its way.
    if (!request) return json({ success: true, skipped: "nothing_to_ask" });
    const outcome = await sendTextPrompt(channel, {
      receiverId: receiver_id,
      requestId: request.id,
      type: request.type ?? body.type,
      retryLogId,
    });
    return outcome.recorded || !outcome.failure
      ? json({ success: !outcome.failure, sent: outcome.failure ? 0 : 1, failed: outcome.failure ? 1 : 0 })
      : json({ error: "Prompt failed and could not be recorded" }, 503);
  }

  /**
   * One row per prompt. False when a new row could not be written, which leaves
   * nothing for retry_undelivered_notifications to find.
   */
  async function recordOutcome(failure: ChannelFailure | null): Promise<boolean> {
    const row = buildPromptLogRow(receiver_id, request?.id ?? null, failure, Date.now());
    if (retryLogId) {
      // retry_count and next_retry_at are deliberately NOT touched here. The
      // pg_cron retry job sets both before it triggers this function, so doing
      // it again would burn two of the three retries per attempt (US-EDGE002).
      // A row the device confirmed while this was sending stays confirmed.
      await supabaseAdmin
        .from("notification_log")
        .update({ status: row.status, error_message: row.error_message })
        .eq("id", retryLogId)
        .is("delivery_confirmed_at", null);
      return true;
    }
    const { error } = await supabaseAdmin.from("notification_log").insert(row);
    if (error) {
      logError("Could not record check-in prompt outcome", error.message, {
        path: "/send-checkin-notification",
        userId: receiver_id,
      });
    }
    return !error;
  }
  const notRecorded = () => json({ error: "Prompt failed and could not be recorded" }, 503);

  if (!tokens?.length) {
    const recorded = await recordOutcome({ reason: "no active push tokens", retryable: false });
    return recorded ? json({ error: "No active push tokens for receiver" }, 404) : notRecorded();
  }

  // The retry job says "scheduled" for every prompt. Repeat an on-demand one as
  // what it was: from the owner, not "Good morning!" at whatever hour it is.
  const type = request?.type ?? body.type;
  const nameOf = (type === "on_demand" && request?.requested_by) || receiver_id;
  const { data: user } = await supabaseAdmin
    .from("users")
    .select("display_name")
    .eq("id", nameOf)
    .single();

  // Fetch receiver_mode from receiver_settings via family_members
  let receiverMode: string | undefined;
  let alertsOn = true;
  const { data: memberRow } = await supabaseAdmin
    .from("family_members")
    .select("id")
    .eq("user_id", receiver_id)
    .eq("family_id", family_id)
    .eq("status", "active")
    .single();

  if (memberRow) {
    const { data: settings } = await supabaseAdmin
      .from("receiver_settings")
      .select("receiver_mode, escalation_enabled")
      .eq("family_member_id", memberRow.id)
      .single();

    if (settings?.receiver_mode) {
      receiverMode = settings.receiver_mode;
    }
    alertsOn = settings?.escalation_enabled !== false;
  }

  const requestId = request?.id || crypto.randomUUID();
  const displayName = user?.display_name || "Your family";

  // Null when no pending request row exists (requestId is then a fresh UUID) or
  // when the receiver is on a single-window schedule. Both mean day-level.
  const slotKey = request?.slot_key ?? null;

  const apnsPayload = buildCheckinPayload(displayName, requestId, type, undefined, receiverMode, slotKey);
  const fcmPayload = buildFCMCheckinPayload(displayName, requestId, receiver_id, type, undefined, receiverMode, slotKey);

  // A solo user prompts themselves, so there is no family to let know. The text is
  // the one place a build that has never heard of solo families can say it when
  // nobody would be alerted.
  if (request?.requested_by === receiver_id && await checksInForSelf(receiver_id, family_id) === "yes") {
    const promptBody = soloPromptBody(await countFriends(family_id), alertsOn);
    apnsPayload.aps.alert.body = promptBody;
    fcmPayload.body = promptBody;
    fcmPayload.data = { ...fcmPayload.data, body: promptBody };
  }

  // Send to all active tokens, routing by platform
  const { sent, failed, failure } = await pushToDevices(
    tokens,
    (t) =>
      t.platform === "android"
        ? sendFCMNotification(t.token, fcmPayload)
        // Default to APNs (ios or unknown platform)
        : sendPushNotification(t.token, apnsPayload, {
          collapseId: `${type === "on_demand" ? "ondemand" : "checkin"}-${family_id}`,
        }),
    (t) => deactivatePushToken(t, receiver_id),
  );

  // A prompt that failed is retried from its log row. Without one, ask the
  // outbox instead; never both.
  if (!(await recordOutcome(failure)) && failure) return notRecorded();

  console.log(
    `Notification sent: receiver=${receiver_id}, type=${type}, ` +
    `total=${sent + failed}, success=${sent}, failed=${failed}`
  );

  return json({ success: sent > 0, sent, failed });
}
