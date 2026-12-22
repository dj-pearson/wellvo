import { supabaseAdmin } from "../../shared/supabase.ts";
import { sendPushNotification, buildCheckinPayload } from "../../shared/apns.ts";
import type { APNsPayload } from "../../shared/apns.ts";
import { sendFCMNotification, buildFCMCheckinPayload, buildFCMAlertPayload } from "../../shared/fcm.ts";
import { buildEscalationSMS } from "../../shared/sms.ts";
import { logWarn, logError } from "../../shared/logger.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { sanitizeDisplayName } from "../../shared/validation.ts";
import { deactivateDeadTokens } from "../../shared/push-tokens.ts";
import { deliverAlert } from "../../shared/alert-delivery.ts";
import type { AlertMessage } from "../../shared/alert-delivery.ts";
import type { AlertRecipient } from "../../shared/alert-fanout.ts";
import { decideStep, ownerWasReached, planResend } from "../../shared/escalation-outcome.ts";
import type { PriorRow } from "../../shared/escalation-outcome.ts";
import { escalatesToFriends, tellNobodyWasAlerted } from "../../shared/solo-family.ts";
import { buildFriendAlert } from "../../shared/solo-copy.ts";
import { textChannelFor } from "../../shared/text-checkins.ts";
import { buildReminderText } from "../../shared/sms-copy.ts";

const PATH = "/escalation-tick";

interface PushToken {
  token: string;
  platform: string;
}

async function sendByPlatform(
  tokens: PushToken[],
  // APNsPayload, not Record<string, unknown>: the wider type let a payload with
  // a bad `aps` shape through this helper and only failed at the sendPushNotification
  // call inside it (US-EDGE002). Typing the parameter means a malformed alert is
  // caught at the caller that built it.
  apnsPayload: APNsPayload,
  fcmTitle: string,
  fcmBody: string,
  fcmData: Record<string, string>,
  apnsOptions?: { priority?: number; collapseId?: string },
): Promise<{ success: boolean; statusCode: number; reason?: string }[]> {
  // `return await` rather than dropping async — see shared/ai.ts for why.
  return await Promise.all(
    tokens.map((t) => {
      if (t.platform === "android") {
        return sendFCMNotification(t.token, buildFCMAlertPayload(fcmTitle, fcmBody, fcmData));
      }
      return sendPushNotification(t.token, apnsPayload, apnsOptions);
    })
  );
}

/**
 * True when a query failed, as opposed to matching no row, which `.single()`
 * reports as PGRST116.
 */
function lookupFailed(error: { code?: string } | null): boolean {
  return error != null && error.code !== "PGRST116";
}

/**
 * Not everyone was told, and trying again might work. The dispatch outbox
 * (migration 00056) takes a 2xx as final and resends on a 503. Before that
 * migration nothing reads the status.
 */
function resendResponse(step: number, error: string): Response {
  return new Response(
    JSON.stringify({ error, escalation_step: step }),
    { status: 503, headers: { "Content-Type": "application/json" } }
  );
}

function lookupFailedResponse(step: number, userId?: string): Response {
  logError("Escalation step could not look up its recipients", null, {
    path: PATH,
    userId,
    escalation_step: step,
  });
  return resendResponse(step, "Could not look up recipients");
}

/**
 * A missing request alone does not say so: before migration 00069, requests also
 * went with the account of whoever had started them. In doubt, the alert goes out.
 */
async function accountIsGone(userId: string): Promise<boolean> {
  const { data, error } = await supabaseAdmin.from("users").select("id").eq("id", userId).maybeSingle();
  return !data && !lookupFailed(error);
}

interface EscalationRequest {
  request_id?: string;
  receiver_id: string;
  family_id: string;
  escalation_step?: number;
  owner_id?: string;
  // Special alert fields
  type?: "geofence_alert" | "low_battery_alert";
  distance_meters?: number;
  display_name?: string;
  battery_level?: number;
}

export async function handleEscalationTick(req: Request, _auth: AuthResult): Promise<Response> {
  // This function is service-role-only (enforced by server.ts route config)
  const body: EscalationRequest = await req.json();
  const { request_id, receiver_id, family_id, escalation_step, owner_id } = body;

  // Handle geofence alert — send urgent push to family owner
  if (body.type === "geofence_alert") {
    const { data: family } = await supabaseAdmin
      .from("families")
      .select("owner_id")
      .eq("id", family_id)
      .single();

    if (family?.owner_id) {
      const { data: ownerTokens } = await supabaseAdmin
        .from("push_tokens")
        .select("token, platform")
        .eq("user_id", family.owner_id)
        .eq("is_active", true);

      if (ownerTokens?.length) {
        const displayName = sanitizeDisplayName(body.display_name || "A family member");
        const distance = body.distance_meters ? Math.round(body.distance_meters) : "unknown";
        const alertTitle = "Location Alert";
        const alertBody = `${displayName} may have left their safe zone (${distance}m from home).`;
        const payload = {
          aps: {
            alert: { title: alertTitle, body: alertBody },
            sound: "urgent.caf",
            "interruption-level": "critical" as const,
            "thread-id": `geofence-${family_id}`,
            // LOCATION_ALERT has been registered by the app all along, with a
            // "View Details" action, and nothing ever sent it.
            category: "LOCATION_ALERT",
          },
          type: "geofence_alert",
          receiver_id,
        };

        const results = await sendByPlatform(
          ownerTokens, payload, alertTitle, alertBody,
          { type: "geofence_alert", receiver_id },
          { priority: 10 },
        );
        await deactivateDeadTokens(ownerTokens, results, family.owner_id);
      }
    }

    return new Response(
      JSON.stringify({ success: true, type: "geofence_alert" }),
      { headers: { "Content-Type": "application/json" } }
    );
  }

  // Handle low battery alert — notify owner their receiver's phone is dying
  if (body.type === "low_battery_alert") {
    const targetOwnerId = body.owner_id || owner_id;
    if (targetOwnerId) {
      const { data: ownerTokens } = await supabaseAdmin
        .from("push_tokens")
        .select("token, platform")
        .eq("user_id", targetOwnerId)
        .eq("is_active", true);

      if (ownerTokens?.length) {
        const displayName = sanitizeDisplayName(body.display_name || "A family member");
        const batteryPct = body.battery_level != null ? Math.round(body.battery_level * 100) : "low";
        const alertTitle = "Low Battery Warning";
        const alertBody = `${displayName}'s phone battery is at ${batteryPct}%. If they miss their check-in, their phone may be off.`;
        const payload = {
          aps: {
            alert: { title: alertTitle, body: alertBody },
            sound: "default",
            "interruption-level": "time-sensitive" as const,
            "thread-id": `battery-${family_id}`,
            category: "LOCATION_ALERT",
          },
          type: "low_battery_alert",
          receiver_id,
        };

        const results = await sendByPlatform(
          ownerTokens, payload, alertTitle, alertBody,
          { type: "low_battery_alert", receiver_id },
          { priority: 10 },
        );
        await deactivateDeadTokens(ownerTokens, results, targetOwnerId);
      }
    }

    return new Response(
      JSON.stringify({ success: true, type: "low_battery_alert" }),
      { headers: { "Content-Type": "application/json" } }
    );
  }

  // pg_cron advanced this step and POSTed here; the receiver may have checked
  // in during that gap. Alerting now would tell the owner someone missed a
  // check-in they had just made. Nor did someone whose account is gone miss
  // anything (TOP-026).
  if (request_id && escalation_step != null) {
    const { data: current, error: currentError } = await supabaseAdmin
      .from("checkin_requests")
      .select("status")
      .eq("id", request_id)
      .maybeSingle();
    const answered = current != null && current.status !== "pending";
    if (answered || (!current && !lookupFailed(currentError) && await accountIsGone(receiver_id))) {
      return new Response(
        JSON.stringify({ success: true, skipped: "request_not_pending", escalation_step }),
        { headers: { "Content-Type": "application/json" } }
      );
    }
  }

  if (escalation_step == null) {
    return new Response(
      JSON.stringify({ success: true, escalation_step }),
      { headers: { "Content-Type": "application/json" } }
    );
  }

  if (escalation_step <= 1) {
    // Step 1: Second reminder to receiver
    //
    // A check-in reminder is only actionable if it carries the request it is
    // about: the app keys its notification actions off checkin_request_id and
    // silently ignores a payload without one. Sending it anyway produces a
    // notification whose buttons do nothing, which is worse than not sending:
    // the receiver believes they answered. So skip and say why.
    if (!request_id) {
      logWarn("Skipping step-1 reminder with no request_id", { path: PATH, userId: receiver_id });
      return new Response(
        JSON.stringify({ success: true, escalation_step }),
        { headers: { "Content-Type": "application/json" } }
      );
    }

    // Carry the window this reminder is chasing, so a receiver who answers it
    // while offline queues against the right slot instead of day-level
    // (US-IOS138). A failed lookup is not worth failing the reminder over:
    // null just means day-level, which is what happened before this existed.
    const { data: requestRow } = await supabaseAdmin
      .from("checkin_requests")
      .select("slot_key")
      .eq("id", request_id)
      .single();
    const slotKey = (requestRow?.slot_key as string | null | undefined) ?? null;

    const channel = await textChannelFor(receiver_id, family_id);
    if (channel === "unknown") return lookupFailedResponse(escalation_step, receiver_id);
    // They replied STOP: nothing to send, and the family is told at the next step.
    if (channel !== "app" && !channel.active) {
      return new Response(
        JSON.stringify({ success: true, skipped: "texts_stopped", escalation_step }),
        { headers: { "Content-Type": "application/json" } }
      );
    }

    return await runStep(body, escalation_step, [{ userId: receiver_id, role: "receiver" }], {
      apns: buildCheckinPayload("", request_id, "escalation", escalation_step, undefined, slotKey),
      apnsOptions: { priority: 10 },
      fcm: buildFCMCheckinPayload("", request_id, receiver_id, "escalation", escalation_step, undefined, slotKey),
      sms: channel === "app" ? "" : buildReminderText(channel.ownerName),
    }, false, channel === "app" ? undefined : channel.phone);
  }

  const { data: receiver } = await supabaseAdmin
    .from("users")
    .select("display_name")
    .eq("id", receiver_id)
    .single();

  // In a solo family step 2 goes to the friends, and step 3 to any of them that
  // step 2 did not reach.
  const solo = await escalatesToFriends(owner_id, receiver_id, family_id);

  if (escalation_step === 2 && !solo) {
    // Step 2: Alert to Owner
    const name = sanitizeDisplayName(receiver?.display_name || "Your family member");
    const title = "Missed Check-In";
    const text = `${name} hasn't checked in yet. They've been reminded twice.`;
    return await runStep(body, escalation_step, owner_id ? [{ userId: owner_id, role: "owner" }] : [], {
      apns: {
        aps: {
          alert: { title, body: text },
          sound: "urgent.caf",
          "interruption-level": "time-sensitive" as const,
          "thread-id": `alert-${request_id}`,
          // Without a category iOS renders this with NO action buttons, so the
          // one notification the owner most needs to act on offered nothing but
          // "open the app and go find them". URGENT_ALERT is registered by the
          // app and carries "Call Now".
          category: "URGENT_ALERT",
        },
        checkin_request_id: request_id,
        // "Call Now" looks the number up by receiver_id.
        receiver_id,
        type: "owner_alert",
      },
      apnsOptions: { priority: 10 },
      fcm: buildFCMAlertPayload(title, text, {
        checkin_request_id: request_id || "",
        type: "owner_alert",
        receiver_id,
      }),
      sms: buildEscalationSMS(name, "owner_alert"),
      email: { kind: "missed_checkin", title, text, receiverName: name, checkinRequestId: request_id },
    });
  }

  // Step 3: Alert to all Viewers
  const { data: viewers, error: viewersError } = await supabaseAdmin
    .from("family_members")
    .select("user_id")
    .eq("family_id", family_id)
    .eq("role", "viewer")
    .eq("status", "active");
  if (viewersError) return lookupFailedResponse(escalation_step);
  const recipients = (viewers ?? []).map((v: { user_id: string }) => ({ userId: v.user_id, role: "viewer" as const }));

  if (solo) {
    const friend = sanitizeDisplayName(receiver?.display_name || "Your friend");
    return await runStep(body, escalation_step, recipients, buildFriendAlert(friend, receiver_id, request_id), true);
  }

  const name = sanitizeDisplayName(receiver?.display_name || "A family member");
  const title = "Family Alert";
  const text = `${name} has missed their check-in today.`;
  return await runStep(
    body,
    escalation_step,
    recipients,
    {
      apns: {
        aps: {
          alert: { title, body: text },
          sound: "default",
          "interruption-level": "active" as const,
          // A viewer cannot stand an escalation down, so this gets the
          // read-only category rather than URGENT_ALERT's "Call Now".
          category: "LOCATION_ALERT",
          "thread-id": `alert-${request_id}`,
        },
        checkin_request_id: request_id,
        receiver_id,
        type: "viewer_alert",
      },
      fcm: buildFCMAlertPayload(title, text, {
        checkin_request_id: request_id || "",
        type: "viewer_alert",
        receiver_id,
      }),
      sms: buildEscalationSMS(name, "viewer_alert"),
      email: { kind: "missed_checkin", title, text, receiverName: name, checkinRequestId: request_id },
    },
  );
}

/** The receiver's SMS opt-in covers the owner's alert and the viewers' alike. */
async function readSmsSetting(receiverId: string, familyId: string): Promise<{ enabled: boolean; failed: boolean }> {
  const { data: member, error: memberError } = await supabaseAdmin
    .from("family_members")
    .select("id")
    .eq("user_id", receiverId)
    .eq("family_id", familyId)
    .maybeSingle();
  if (!member) return { enabled: false, failed: lookupFailed(memberError) };
  const { data: settings, error: settingsError } = await supabaseAdmin
    .from("receiver_settings")
    .select("sms_escalation_enabled")
    .eq("family_member_id", member.id)
    .maybeSingle();
  return { enabled: settings?.sms_escalation_enabled ?? false, failed: lookupFailed(settingsError) };
}

/** Send one step, record who it reached, and act on the ones it did not. */
async function runStep(
  body: EscalationRequest,
  step: number,
  recipients: AlertRecipient[],
  message: AlertMessage,
  /** The recipients are a solo user's friends, at step 2 as well as 3. */
  solo = false,
  /** Set when the receiver checks in by text. */
  textTo?: string,
): Promise<Response> {
  const { request_id, receiver_id, family_id } = body;
  const role = step <= 1 ? "receiver" : step === 2 && !solo ? "owner" : "viewer";

  let prior: PriorRow[] = [];
  if (request_id) {
    const { data, error } = await supabaseAdmin
      .from("notification_log")
      .select("id, user_id, type, status, error_message")
      .eq("checkin_request_id", request_id)
      .in("type", ["escalation", "owner_alert", "viewer_alert"]);
    // Unread, everyone counts as not told: a repeated alert beats a missing one.
    if (error) logWarn("Could not read earlier alert outcomes", { path: PATH, error: error.message });
    prior = data ?? [];
  }
  const { toSend, alreadyReached, existingRowIds, alreadyEmailed } = planResend(recipients, prior);

  const sms = role === "receiver" || toSend.length === 0
    ? { enabled: textTo !== undefined, failed: false }
    : await readSmsSetting(receiver_id, family_id);
  const sent = await deliverAlert({
    recipients: toSend,
    messageFor: () => message,
    smsEnabled: sms.enabled,
    checkinRequestId: request_id,
    existingRowIds,
    alreadyEmailed,
    callerReportsFailure: true,
    textTo,
    path: PATH,
  });

  const decision = decideStep({
    role,
    recipients: recipients.length,
    reached: alreadyReached + sent.reached,
    emailedOnly: sent.emailedOnly,
    unreachedRetryable: sent.unreachedRetryable,
    settingsFailed: sms.failed,
    // In a solo family the owner is who missed it. A step 2 sent before this code was
    // deployed went to them, and does not mean that anyone else knows.
    ownerReached: !solo && ownerWasReached(prior),
  });

  let resend = decision.resend;
  if (decision.bringForwardViewers && request_id && !(await bringForwardViewers(request_id))) {
    resend = true;
  }
  // Solo step 2 leaves it to the resend or step 3 when they might still get through:
  // it is reported once, and must not be reported too early.
  const settled = !solo || step > 2 || !resend;
  if (decision.nobodyReached && settled && await claimUnreachedReport(request_id)) {
    logError("Missed check-in: nobody in the family could be alerted", null, {
      path: PATH,
      request_id,
      family_id,
      viewers: recipients.length,
    });
    if (solo) await tellNobodyWasAlerted(receiver_id, recipients.length, PATH);
  }

  if (resend) return resendResponse(step, "Not everyone could be alerted");
  return new Response(
    JSON.stringify({ success: true, escalation_step: step }),
    { headers: { "Content-Type": "application/json" } }
  );
}

/**
 * Make the viewer step due now. False when the update failed.
 *
 * Only while the request is still waiting on step 2: on a resend the viewers may
 * have been told already, and escalation_tick would take an early clock at step 3
 * as the cue to close the request. A null clock means the owner stood the
 * escalation down, and gt() leaves it null.
 */
async function bringForwardViewers(requestId: string): Promise<boolean> {
  const now = new Date().toISOString();
  const { error } = await supabaseAdmin
    .from("checkin_requests")
    .update({ next_escalation_at: now })
    .eq("id", requestId)
    .eq("status", "pending")
    .eq("escalation_step", 2)
    .gt("next_escalation_at", now);
  if (error) logWarn("Could not bring the viewer alert forward", { path: PATH, error: error.message });
  return !error;
}

/**
 * True for the first caller per request. Only a duplicate key means it was
 * already reported; any other failure, including the table not existing before
 * migration 00057, still reports.
 */
async function claimUnreachedReport(requestId: string | undefined): Promise<boolean> {
  if (!requestId) return true;
  const { error } = await supabaseAdmin
    .from("unreached_requests")
    .insert({ checkin_request_id: requestId });
  return error?.code !== "23505";
}
