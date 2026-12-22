import { supabaseAdmin } from "../../shared/supabase.ts";
import { sendPushNotification, buildCheckinPayload } from "../../shared/apns.ts";
import { sendFCMNotification, buildFCMCheckinPayload } from "../../shared/fcm.ts";
import { pushToDevices } from "../../shared/alert-fanout.ts";
import type { ChannelFailure } from "../../shared/alert-fanout.ts";
import { deactivatePushToken } from "../../shared/push-tokens.ts";
import { buildPromptLogRow } from "../../shared/escalation-outcome.ts";
import { logError } from "../../shared/logger.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { sendTextPrompt, textChannelFor } from "../../shared/text-checkins.ts";

interface OnDemandRequest {
  receiver_id: string;
  family_id: string;
}

export async function handleOnDemandCheckin(req: Request, auth: AuthResult): Promise<Response> {
  const body: OnDemandRequest = await req.json();
  const { receiver_id, family_id } = body;

  // Get the family and verify ownership
  const { data: family } = await supabaseAdmin
    .from("families")
    .select("owner_id")
    .eq("id", family_id)
    .single();

  if (!family) {
    return new Response(
      JSON.stringify({ error: "Family not found" }),
      { status: 404, headers: { "Content-Type": "application/json" } }
    );
  }

  // AUTHORIZATION: Verify the requesting user is the family owner
  if (!auth.isServiceRole) {
    if (!auth.userId || auth.userId !== family.owner_id) {
      return new Response(
        JSON.stringify({ error: "Only the family owner can send check-in requests" }),
        { status: 403, headers: { "Content-Type": "application/json" } }
      );
    }
  }

  // Verify the receiver is an active member of this family
  const { data: receiverMember } = await supabaseAdmin
    .from("family_members")
    .select("id, role, status")
    .eq("family_id", family_id)
    .eq("user_id", receiver_id)
    .eq("status", "active")
    .single();

  if (!receiverMember || receiverMember.role !== "receiver") {
    return new Response(
      JSON.stringify({ error: "Receiver not found in this family" }),
      { status: 404, headers: { "Content-Type": "application/json" } }
    );
  }

  const channel = await textChannelFor(receiver_id, family_id);
  if (channel !== "app" && channel !== "unknown" && !channel.active) {
    // A request nobody can be asked about would only end in a missed check-in alert.
    return new Response(
      JSON.stringify({ error: "They replied STOP, so we can't text them. They can text START to get check-ins again." }),
      { status: 409, headers: { "Content-Type": "application/json" } }
    );
  }

  // Get the owner's name for the notification
  const { data: owner } = await supabaseAdmin
    .from("users")
    .select("display_name")
    .eq("id", family.owner_id)
    .single();

  // Get receiver settings for grace period
  let gracePeriod = 30;
  const { data: settings } = await supabaseAdmin
    .from("receiver_settings")
    .select("grace_period_minutes")
    .eq("family_member_id", receiverMember.id)
    .single();

  if (settings) gracePeriod = settings.grace_period_minutes;

  // Create check-in request
  const { data: request, error: requestError } = await supabaseAdmin
    .from("checkin_requests")
    .insert({
      family_id,
      receiver_id,
      requested_by: family.owner_id,
      type: "on_demand",
      status: "pending",
      escalation_step: 0,
      next_escalation_at: new Date(Date.now() + gracePeriod * 60 * 1000).toISOString(),
    })
    .select()
    .single();

  if (requestError || !request) {
    return new Response(
      JSON.stringify({ error: "Failed to create check-in request" }),
      { status: 500, headers: { "Content-Type": "application/json" } }
    );
  }

  // The request exists by now and escalates on its own clock, so failing to send
  // it does not turn the answer into an error.
  if (channel !== "app" && channel !== "unknown") {
    const { failure } = await sendTextPrompt(channel, {
      receiverId: receiver_id,
      requestId: request.id,
      type: "on_demand",
    });
    return new Response(
      JSON.stringify({ success: true, request_id: request.id, device_reached: failure === null, channel: "sms" }),
      { headers: { "Content-Type": "application/json" } }
    );
  }

  // Send push notification. The request exists by now and escalates on its own
  // clock, so nothing below turns the answer into an error.
  const { data: tokens, error: tokenError } = await supabaseAdmin
    .from("push_tokens")
    .select("token, platform")
    .eq("user_id", receiver_id)
    .eq("is_active", true);

  let failure: ChannelFailure | null;
  if (tokenError) {
    failure = { reason: `push token lookup failed: ${tokenError.message}`, retryable: true };
  } else {
    const displayName = owner?.display_name || "Your family";
    const apnsPayload = buildCheckinPayload(displayName, request.id, "on_demand");
    const fcmPayload = buildFCMCheckinPayload(displayName, request.id, receiver_id, "on_demand");
    ({ failure } = await pushToDevices(
      tokens ?? [],
      (t) =>
        t.platform === "android"
          ? sendFCMNotification(t.token, fcmPayload)
          : sendPushNotification(t.token, apnsPayload, { collapseId: `ondemand-${family_id}` }),
      (t) => deactivatePushToken(t, receiver_id),
    ));
  }

  // The row retry_undelivered_notifications resends from, as for a scheduled
  // prompt. No dispatch outbox stands behind this call, so losing the row loses
  // the retries.
  const { error: logRowError } = await supabaseAdmin
    .from("notification_log")
    .insert(buildPromptLogRow(receiver_id, request.id, failure, Date.now()));
  if (logRowError) {
    logError("Could not record check-in prompt outcome", logRowError.message, {
      path: "/on-demand-checkin",
      userId: receiver_id,
    });
  }

  // With texting switched off, or the channel unreadable, someone who checks in by
  // text ends up here with no device. Their owner must not hear about a phone.
  let byText = false;
  if (failure) {
    const { data } = await supabaseAdmin
      .from("receiver_settings")
      .select("check_in_channel")
      .eq("family_member_id", receiverMember.id)
      .maybeSingle();
    byText = data?.check_in_channel === "sms";
  }

  return new Response(
    JSON.stringify({
      // The request was created. Shipped apps read these two; whether anyone's
      // phone got the prompt is device_reached.
      success: true,
      request_id: request.id,
      /** Apple or Google accepted the prompt for at least one device. */
      device_reached: failure === null,
      /** Only for someone who checks in by text; absent means the app. */
      ...(byText ? { channel: "sms" } : {}),
    }),
    { headers: { "Content-Type": "application/json" } }
  );
}
