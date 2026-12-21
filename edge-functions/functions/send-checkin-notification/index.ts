import { supabaseAdmin } from "../../shared/supabase.ts";
import { sendPushNotification, buildCheckinPayload } from "../../shared/apns.ts";
import { sendFCMNotification, buildFCMCheckinPayload } from "../../shared/fcm.ts";
import { logError } from "../../shared/logger.ts";
import type { AuthResult } from "../../shared/auth.ts";

interface SendCheckinRequest {
  receiver_id: string;
  family_id: string;
  type: "scheduled" | "on_demand";
  is_retry?: boolean;
  notification_log_id?: string;
}

export async function handleSendCheckinNotification(req: Request, _auth: AuthResult): Promise<Response> {
  // This function is service-role-only (enforced by server.ts route config)
  const body: SendCheckinRequest = await req.json();
  const { receiver_id, family_id, type, is_retry, notification_log_id } = body;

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
    return new Response(
      JSON.stringify({ error: "Could not look up push tokens" }),
      { status: 503, headers: { "Content-Type": "application/json" } }
    );
  }

  if (!tokens?.length) {
    return new Response(
      JSON.stringify({ error: "No active push tokens for receiver" }),
      { status: 404, headers: { "Content-Type": "application/json" } }
    );
  }

  // Get the receiver's display name
  const { data: user } = await supabaseAdmin
    .from("users")
    .select("display_name")
    .eq("id", receiver_id)
    .single();

  // Fetch receiver_mode from receiver_settings via family_members
  let receiverMode: string | undefined;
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
      .select("receiver_mode")
      .eq("family_member_id", memberRow.id)
      .single();

    if (settings?.receiver_mode) {
      receiverMode = settings.receiver_mode;
    }
  }

  // Find or create a pending check-in request
  // slot_key comes along so the device can attribute an OFFLINE answer to the
  // right window (US-IOS138). Online answers don't need it — the server reads it
  // off the request — so it is only ever a hint, never authoritative.
  const { data: existingRequest } = await supabaseAdmin
    .from("checkin_requests")
    .select("id, slot_key")
    .eq("receiver_id", receiver_id)
    .eq("family_id", family_id)
    .eq("status", "pending")
    .order("created_at", { ascending: false })
    .limit(1)
    .single();

  const requestId = existingRequest?.id || crypto.randomUUID();
  const displayName = user?.display_name || "Your family";

  // Build payloads for each platform
  // Null when no pending request row exists (requestId is then a fresh UUID) or
  // when the receiver is on a single-window schedule — both mean day-level.
  const slotKey = (existingRequest?.slot_key as string | null | undefined) ?? null;

  const apnsPayload = buildCheckinPayload(displayName, requestId, type, undefined, receiverMode, slotKey);
  const fcmPayload = buildFCMCheckinPayload(displayName, requestId, receiver_id, type, undefined, receiverMode, slotKey);

  // Send to all active tokens, routing by platform
  const results = await Promise.all(
    tokens.map((t: { token: string; platform: string }) => {
      if (t.platform === "android") {
        return sendFCMNotification(t.token, fcmPayload);
      } else {
        // Default to APNs (ios or unknown platform)
        return sendPushNotification(t.token, apnsPayload, {
          collapseId: `checkin-${family_id}`,
        });
      }
    })
  );

  // Log notifications with retry tracking
  for (const result of results) {
    if (is_retry && notification_log_id) {
      // retry_count is deliberately NOT touched here. The pg_cron retry job
      // owns it — migration 00012 does `SET retry_count = rec.retry_count + 1`
      // before it re-triggers this function — so incrementing it again would
      // burn two of the three retries per attempt and cut the retry budget in
      // half. The line that used to sit here,
      // `retry_count: supabaseAdmin.rpc ? undefined : undefined`, was a no-op
      // that always evaluated to undefined and was dropped by JSON.stringify,
      // which is the only reason the double-count never happened (US-EDGE002).
      await supabaseAdmin
        .from("notification_log")
        .update({
          status: result.success ? "sent" : "failed",
        })
        .eq("id", notification_log_id);
    } else {
      await supabaseAdmin.from("notification_log").insert({
        user_id: receiver_id,
        checkin_request_id: requestId,
        type: "checkin_reminder",
        status: result.success ? "sent" : "failed",
        next_retry_at: result.success
          ? new Date(Date.now() + 2 * 60 * 1000).toISOString()
          : null,
        max_retries: 3,
      });
    }
  }

  // Deactivate tokens that returned errors indicating invalid/expired tokens
  for (let i = 0; i < results.length; i++) {
    const isInvalidToken =
      results[i].statusCode === 410 || // APNs expired
      results[i].reason === "NOT_FOUND" || // FCM unregistered
      results[i].reason === "UNREGISTERED"; // FCM unregistered

    if (isInvalidToken) {
      await supabaseAdmin
        .from("push_tokens")
        .update({ is_active: false })
        .eq("token", tokens[i].token);

      console.log(`Deactivated invalid ${tokens[i].platform} token for user ${receiver_id}`);
    }
  }

  const successCount = results.filter((r) => r.success).length;

  console.log(
    `Notification sent: receiver=${receiver_id}, type=${type}, ` +
    `total=${results.length}, success=${successCount}, failed=${results.length - successCount}`
  );

  return new Response(
    JSON.stringify({
      success: successCount > 0,
      sent: successCount,
      failed: results.length - successCount,
    }),
    { headers: { "Content-Type": "application/json" } }
  );
}
