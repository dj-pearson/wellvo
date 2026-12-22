import { supabaseAdmin } from "../../shared/supabase.ts";
import { sendPushNotification } from "../../shared/apns.ts";
import { endEscalationLiveActivities } from "../../shared/live-activity.ts";
import { sendFCMNotification, buildFCMAlertPayload } from "../../shared/fcm.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { isValidUUID, isValidTimezone, validateLocationFields, sanitizeDisplayName, truncateString, coerceNumericFields } from "../../shared/validation.ts";
import { localDateString, localDayBoundsUTC, resolveOccurredAt, formatOccurredAt, replayAnswersRequest } from "../../shared/checkin-time.ts";
import {
  buildUrgentAlertText,
  buildUrgentSMS,
  pickDuplicateOfRoutine,
  planUrgentAlert,
  runExclusive,
  URGENT_DEDUP_WINDOW_MS,
  urgentAlertType,
  urgentOutcome,
} from "../../shared/urgent-response.ts";
import type { PriorAlert, UrgentAlertType, UrgentOutcome } from "../../shared/urgent-response.ts";
import type { PendingRequest } from "../../shared/checkin-time.ts";
import { selectAlertRecipients } from "../../shared/alert-fanout.ts";
import { deliverAlert } from "../../shared/alert-delivery.ts";
import { logError } from "../../shared/logger.ts";
import { deactivateDeadTokens } from "../../shared/push-tokens.ts";
import { mayCheckIn } from "../../shared/solo-family.ts";
import { friendUrgentMessage } from "../../shared/solo-copy.ts";

function haversineDistance(
  lat1: number, lon1: number,
  lat2: number, lon2: number
): number {
  const R = 6371000;
  const toRad = (deg: number) => deg * (Math.PI / 180);
  const dLat = toRad(lat2 - lat1);
  const dLon = toRad(lon2 - lon1);
  const a =
    Math.sin(dLat / 2) ** 2 +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLon / 2) ** 2;
  return R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

interface ProcessCheckinRequest {
  checkin_request_id?: string;
  receiver_id?: string;
  family_id?: string;
  source?: string;
  response_type?: "ok" | "need_help" | "call_me";
  latitude?: number;
  longitude?: number;
  location_accuracy_meters?: number;
  battery_level?: number;
  location_label?: string;
  kid_response_type?: string;
  slot_key?: string;
  /**
   * RFC 3339 instant the check-in was actually made, for a check-in replayed
   * from an app's offline queue (US-IOS147). Optional and additive: clients
   * that omit it get exactly the previous behaviour, `now()`.
   */
  occurred_at?: string;
}

export async function handleProcessCheckinResponse(req: Request, auth: AuthResult): Promise<Response> {
  const body: ProcessCheckinRequest = await req.json();
  // Defensive: accept numeric fields whether sent as numbers (current clients)
  // or quoted strings (pre-US-IOS078 builds still in the wild).
  coerceNumericFields(body as Record<string, unknown>,
    ["latitude", "longitude", "location_accuracy_meters", "battery_level"]);

  const requestId = body.checkin_request_id;
  let receiverId = body.receiver_id;
  let familyId = body.family_id;
  const source = body.source || "app";
  const responseType = body.response_type || "ok";

  // Validate UUID formats
  if (requestId && !isValidUUID(requestId)) {
    return new Response(
      JSON.stringify({ error: "Invalid checkin_request_id format" }),
      { status: 400, headers: { "Content-Type": "application/json" } }
    );
  }
  if (receiverId && !isValidUUID(receiverId)) {
    return new Response(
      JSON.stringify({ error: "Invalid receiver_id format" }),
      { status: 400, headers: { "Content-Type": "application/json" } }
    );
  }
  if (familyId && !isValidUUID(familyId)) {
    return new Response(
      JSON.stringify({ error: "Invalid family_id format" }),
      { status: 400, headers: { "Content-Type": "application/json" } }
    );
  }

  // Validate location and battery fields
  const locationError = validateLocationFields(body);
  if (locationError) {
    return new Response(
      JSON.stringify({ error: locationError }),
      { status: 400, headers: { "Content-Type": "application/json" } }
    );
  }

  // Truncate string fields
  if (body.location_label) body.location_label = truncateString(body.location_label, 500);
  // slot_key identifies which scheduled window this check-in satisfies so a
  // receiver with multiple windows/day (US-IOS048) doesn't collapse to one row.
  // Keep it short and stable (e.g. "08:00"); absent = legacy day-level check-in.
  let slotKey = body.slot_key ? truncateString(body.slot_key, 20) : null;

  // If responding by request ID, look it up. Inherit the request's slot_key so a
  // notification tap satisfies the specific window it was sent for, matching the
  // per-window dispatch in migration 00047 (US-IOS089) — unless the client
  // explicitly supplied one.
  if (requestId && !receiverId) {
    const { data: request } = await supabaseAdmin
      .from("checkin_requests")
      .select("receiver_id, family_id, slot_key")
      .eq("id", requestId)
      .single();

    if (!request) {
      return new Response(
        JSON.stringify({ error: "Check-in request not found" }),
        { status: 404, headers: { "Content-Type": "application/json" } }
      );
    }

    receiverId = request.receiver_id;
    familyId = request.family_id;
    if (slotKey === null && request.slot_key) {
      slotKey = truncateString(request.slot_key as string, 20);
    }
  }

  if (!receiverId || !familyId) {
    return new Response(
      JSON.stringify({ error: "receiver_id and family_id are required" }),
      { status: 400, headers: { "Content-Type": "application/json" } }
    );
  }

  // Normalize UUIDs to lowercase — clients (e.g. Swift's UUID.uuidString) may send uppercase
  receiverId = receiverId?.toLowerCase();
  familyId = familyId?.toLowerCase();

  // AUTHORIZATION: Verify the authenticated user IS the receiver
  // Service role calls (from notification actions) are trusted
  if (!auth.isServiceRole) {
    if (!auth.userId || auth.userId.toLowerCase() !== receiverId) {
      return new Response(
        JSON.stringify({ error: "You can only check in for yourself" }),
        { status: 403, headers: { "Content-Type": "application/json" } }
      );
    }
  }

  // Verify the receiver is actually a member of this family
  const { data: membership } = await supabaseAdmin
    .from("family_members")
    .select("id, role, status")
    .eq("family_id", familyId)
    .eq("user_id", receiverId)
    .eq("status", "active")
    .single();

  const { allowed, solo } = await mayCheckIn(membership?.role, receiverId, familyId);
  if (allowed === "unknown") {
    // Not a 403: the apps take that as final and drop the check-in.
    return new Response(
      JSON.stringify({ error: "Could not verify the family, please try again" }),
      { status: 503, headers: { "Content-Type": "application/json" } }
    );
  }
  if (!membership || allowed === "no") {
    return new Response(
      JSON.stringify({ error: "Invalid receiver or family" }),
      { status: 403, headers: { "Content-Type": "application/json" } }
    );
  }

  // Check for existing check-in today in the receiver's local calendar day.
  // Must match the client-side window (`Calendar.current.startOfDay`) so a
  // late-evening-local check-in isn't deduped against the dashboard's
  // next-local-day query.
  const { data: receiverUser } = await supabaseAdmin
    .from("users")
    .select("timezone")
    .eq("id", receiverId)
    .single();
  // An unrecognised zone would make every Intl call below throw and 500 the
  // check-in; UTC is the long-standing fallback for a missing one.
  const receiverTz = receiverUser?.timezone && isValidTimezone(receiverUser.timezone)
    ? receiverUser.timezone
    : "UTC";

  // When did this check-in actually happen? For a live tap that is now. For a
  // row replayed from an app's offline queue it can be hours or days ago
  // (US-IOS147) — and everything below keys off the day it happened, not the
  // day it arrived.
  const occurredAt = resolveOccurredAt(body.occurred_at);
  const { startUTC, endUTC } = localDayBoundsUTC(receiverTz, occurredAt);
  // A backfill is a check-in whose local day is already over. It repairs
  // history; it must not speak for today. Concretely: it does not clear a
  // pending request, does not end a running escalation Live Activity, and any
  // push it sends says which day it is about. Otherwise a three-day-old queued
  // tap would silently stand down today's live escalation.
  //
  // Compared as local dates, not as computed timestamps: comparing two
  // separately derived instants is what let a sub-second difference flag nearly
  // every live check-in as a backfill, so it never closed the pending request
  // and the owner was escalated for a check-in that had happened.
  const isBackfill = localDateString(receiverTz) !== localDateString(receiverTz, occurredAt);
  // Set only for a replayed check-in; see replayAnswersRequest.
  const replay = body.occurred_at ? { occurredAt, slotKey } : undefined;
  // Dedup within the receiver's local day. When a slot_key is supplied, dedup
  // per slot so multiple windows/day stay distinct; otherwise fall back to the
  // legacy day-level dedup. Several rows can match: a day can hold more than
  // one window, and since 00055 an urgent response beside the routine one.
  let existingQuery = supabaseAdmin
    .from("checkins")
    .select()
    .eq("receiver_id", receiverId)
    .eq("family_id", familyId)
    .gte("checked_in_at", startUTC)
    .lt("checked_in_at", endUTC);
  if (slotKey !== null) {
    existingQuery = existingQuery.eq("slot_key", slotKey);
  }
  const { data: existingRows } = await existingQuery
    .order("checked_in_at", { ascending: false })
    .limit(50);
  const existingCheckIn = pickDuplicateOfRoutine((existingRows ?? []) as Record<string, unknown>[]);

  // Decided before the dedup below: a request for help is never a duplicate of
  // the morning's "I'm OK" (TOP-001).
  const alertType = urgentAlertType(responseType, body.kid_response_type);

  if (existingCheckIn && !alertType) {
    // Already checked in today — return existing check-in (not an error)
    // Still mark pending requests as checked_in below
    return markRequestsAndRespond(receiverId, familyId, existingCheckIn, isBackfill, undefined, replay);
  }

  // Calculate distance from home if location is provided
  let distanceFromHome: number | null = null;
  if (body.latitude != null && body.longitude != null) {
    const { data: settings } = await supabaseAdmin
      .from("receiver_settings")
      .select("home_latitude, home_longitude, location_tracking_enabled")
      .eq("family_member_id", membership.id)
      .single();

    if (settings?.location_tracking_enabled && settings.home_latitude != null && settings.home_longitude != null) {
      distanceFromHome = haversineDistance(
        body.latitude, body.longitude,
        settings.home_latitude, settings.home_longitude
      );
    }
  }

  // Record the check-in with location and response type
  const insertData: Record<string, unknown> = {
    receiver_id: receiverId,
    family_id: familyId,
    source,
    response_type: responseType,
  };

  if (body.latitude != null) insertData.latitude = body.latitude;
  if (body.longitude != null) insertData.longitude = body.longitude;
  if (body.location_accuracy_meters != null) insertData.location_accuracy_meters = body.location_accuracy_meters;
  if (distanceFromHome != null) insertData.distance_from_home_meters = Math.round(distanceFromHome);
  if (body.location_label != null) insertData.location_label = body.location_label;
  if (body.kid_response_type != null) insertData.kid_response_type = body.kid_response_type;
  if (slotKey !== null) insertData.slot_key = slotKey;
  // Explicit rather than relying on the column default, so a replayed check-in
  // is stored against the moment it was made. For a live check-in this is
  // within seconds of now() and nothing changes. Every downstream reader —
  // dedup above, streaks, escalation, exported reports — already keys off
  // checked_in_at, so they follow without further change.
  insertData.checked_in_at = occurredAt.toISOString();
  // The receiver's local day, which the unique index (00053) dedups on. Without
  // it an evening check-in and the next morning's (same UTC day west of UTC)
  // collided and the morning one failed.
  insertData.local_date = localDateString(receiverTz, occurredAt);

  if (alertType) {
    const urgent: UrgentResponse = {
      receiverId, familyId, membershipId: membership.id, alertType, occurredAt,
      receiverTz, isBackfill, insertData, existingCheckIn, body, distanceFromHome, solo,
    };
    return await runExclusive(
      `${familyId}:${receiverId}:${alertType}`,
      () => handleUrgentResponse(urgent),
    );
  }

  const { row: checkIn, created } = await recordCheckin(insertData);
  if (checkIn && !created) {
    // A concurrent check-in for the same local day and slot won the race (e.g.
    // the widget and the app at once). It is the same check-in: answer with
    // that row instead of a 500 the client would surface as a failure.
    return markRequestsAndRespond(receiverId, familyId, checkIn, isBackfill, undefined, replay);
  }
  if (!checkIn) return recordFailedResponse();

  // Update battery level on user profile if provided
  await updateBattery(receiverId, body.battery_level);

  // Everything below tells the owner. In a solo family they just did it themselves.
  if (solo) return markRequestsAndRespond(receiverId, familyId, checkIn, isBackfill, undefined, replay);

  const isKidInfoResponse = body.kid_response_type === "picking_me_up" || body.kid_response_type === "can_stay_longer";

  if (isKidInfoResponse) {
    const { data: family } = await supabaseAdmin
      .from("families")
      .select("owner_id")
      .eq("id", familyId)
      .single();

    const { data: receiver } = await supabaseAdmin
      .from("users")
      .select("display_name")
      .eq("id", receiverId)
      .single();

    const displayName = sanitizeDisplayName(receiver?.display_name || "A family member");

    // Non-urgent kid responses — notify owner so they see it in their dashboard
    const kidLabel = body.kid_response_type === "picking_me_up" ? "Pickup Requested" : "Wants to Stay Longer";
    // Same rule as the urgent path: a late-delivered request says when it
    // was sent, so "pick me up" from two days ago does not read as now.
    const kidMessage = (body.kid_response_type === "picking_me_up"
      ? `${displayName} is asking to be picked up.`
      : `${displayName} is asking if they can stay longer.`)
      + (isBackfill ? ` Sent on ${formatOccurredAt(receiverTz, occurredAt.toISOString(), true)}, delivered late.` : "");

    // Create non-urgent alert for owner dashboard
    await supabaseAdmin.from("alerts").insert({
      family_id: familyId,
      receiver_id: receiverId,
      type: body.kid_response_type,
      title: kidLabel,
      message: kidMessage,
      data: {
        checkin_id: checkIn.id,
        latitude: body.latitude,
        longitude: body.longitude,
        location_label: body.location_label,
        kid_response_type: body.kid_response_type,
      },
    });

    // Send non-urgent push to owner
    if (family?.owner_id) {
      const { data: ownerTokens } = await supabaseAdmin
        .from("push_tokens")
        .select("token, platform")
        .eq("user_id", family.owner_id)
        .eq("is_active", true);

      if (ownerTokens?.length) {
        const infoPayload = {
          aps: {
            alert: { title: kidLabel, body: kidMessage },
            sound: "default",
            category: "KID_RESPONSE",
            "thread-id": `kid-${familyId}`,
            "interruption-level": "active" as const,
          },
          checkin_id: checkIn.id,
          receiver_id: receiverId,
          type: body.kid_response_type,
        };

        const fcmData: Record<string, string> = {
          checkin_id: String(checkIn.id),
          receiver_id: receiverId!,
          type: body.kid_response_type || "",
          notification_type: "kid_response",
        };

        const results = await Promise.all(
          ownerTokens.map((t: { token: string; platform: string }) => {
            if (t.platform === "android") {
              return sendFCMNotification(t.token, buildFCMAlertPayload(kidLabel, kidMessage, fcmData));
            }
            return sendPushNotification(t.token, infoPayload, { priority: 5 });
          })
        );

        await deactivateDeadTokens(ownerTokens, results, family.owner_id);
      }
    }
  } else {
    // Routine "I'm OK" — send the owner a confirmation push so they get peace of
    // mind even when the app is closed (the realtime dashboard only updates a
    // foregrounded app). Opt-in via receiver_settings.notify_owner_on_checkin,
    // which defaults to TRUE.
    const { data: settings } = await supabaseAdmin
      .from("receiver_settings")
      .select("notify_owner_on_checkin")
      .eq("family_member_id", membership.id)
      .single();

    // Treat a missing setting/row as opted-in (default on) so existing families
    // start receiving confirmations without having to re-save their settings.
    if (settings?.notify_owner_on_checkin !== false) {
      const { data: family } = await supabaseAdmin
        .from("families")
        .select("owner_id")
        .eq("id", familyId)
        .single();

      if (family?.owner_id) {
        const { data: receiver } = await supabaseAdmin
          .from("users")
          .select("display_name")
          .eq("id", receiverId)
          .single();

        const displayName = sanitizeDisplayName(receiver?.display_name || "A family member");
        const checkedInLocal = formatOccurredAt(receiverTz, checkIn.checked_in_at as string, isBackfill);
        const okTitle = isBackfill ? "Late check-in ✓" : "Checked in ✓";
        const okMessage = isBackfill
          ? `${displayName} checked in on ${checkedInLocal}. Their phone was offline and only just sent it — this does not cover today.`
          : `${displayName} checked in at ${checkedInLocal}.`;

        const { data: ownerTokens } = await supabaseAdmin
          .from("push_tokens")
          .select("token, platform")
          .eq("user_id", family.owner_id)
          .eq("is_active", true);

        if (ownerTokens?.length) {
          const okPayload = {
            aps: {
              alert: { title: okTitle, body: okMessage },
              sound: "default",
              category: "CHECKIN_CONFIRMED",
              "thread-id": `checkin-${familyId}`,
              "interruption-level": "active" as const,
            },
            checkin_id: checkIn.id,
            receiver_id: receiverId,
            type: "checkin_confirmed",
          };

          const fcmData: Record<string, string> = {
            checkin_id: String(checkIn.id),
            receiver_id: receiverId!,
            type: "checkin_confirmed",
            notification_type: "checkin_confirmed",
          };

          const results = await Promise.all(
            ownerTokens.map((t: { token: string; platform: string }) => {
              if (t.platform === "android") {
                return sendFCMNotification(t.token, buildFCMAlertPayload(okTitle, okMessage, fcmData));
              }
              return sendPushNotification(t.token, okPayload, { priority: 5 });
            })
          );

          await deactivateDeadTokens(ownerTokens, results, family.owner_id);
        }
      }
    }
  }

  return markRequestsAndRespond(receiverId, familyId, checkIn, isBackfill, undefined, replay);
}

interface UrgentResponse {
  receiverId: string;
  familyId: string;
  membershipId: string;
  alertType: UrgentAlertType;
  occurredAt: Date;
  receiverTz: string;
  isBackfill: boolean;
  insertData: Record<string, unknown>;
  existingCheckIn: Record<string, unknown> | null;
  body: ProcessCheckinRequest;
  distanceFromHome: number | null;
  /** The owner's own request, in a solo family: only friends are left to tell. */
  solo: boolean;
}

/**
 * Need Help, Call Me and kid SOS (TOP-001). Alerts the owner and every active
 * viewer, whether or not the receiver has already checked in, and whether or not
 * the check-in row could be written: recording it matters less than telling
 * someone.
 */
async function handleUrgentResponse(u: UrgentResponse): Promise<Response> {
  const { receiverId, familyId, alertType, occurredAt, body } = u;
  const path = "/process-checkin-response";

  // An alert is created after the response it reports, so nothing older than
  // the window can match. The extra five minutes absorb clock drift between
  // this container and the database.
  const { data: priorAlerts, error: priorError } = await supabaseAdmin
    .from("alerts")
    .select("id, type, created_at, data")
    .eq("receiver_id", receiverId)
    .eq("family_id", familyId)
    .eq("type", alertType)
    .gte("created_at", new Date(occurredAt.getTime() - URGENT_DEDUP_WINDOW_MS - 5 * 60_000).toISOString())
    .order("created_at", { ascending: false })
    .limit(50);
  if (priorError) {
    logError("Repeat check failed, alerting anyway", priorError.message, { path, userId: receiverId });
  }
  const plan = planUrgentAlert((priorAlerts ?? []) as PriorAlert[], alertType, occurredAt);

  let checkIn: Record<string, unknown> | null = null;
  const priorCheckinId = plan.prior?.data?.checkin_id;
  if (priorCheckinId) {
    const { data } = await supabaseAdmin
      .from("checkins")
      .select()
      .eq("id", priorCheckinId)
      .eq("receiver_id", receiverId)
      .maybeSingle();
    checkIn = data;
  }
  if (!checkIn) {
    const recorded = await recordCheckin(u.insertData);
    checkIn = recorded.row;
    // 00055 has not run yet: the day's row blocks this one. Use it and go on to
    // the alert.
    if (!checkIn && recorded.conflict) checkIn = u.existingCheckIn;
    if (recorded.created) await updateBattery(receiverId, body.battery_level);
  }

  const outcome = plan.action === "skip"
    ? "reached"
    : await sendUrgentAlert(u, checkIn, plan.prior?.id ?? null, path);

  // Nobody to tell is accepted with a 200 in a family. A solo user has nobody else
  // who might notice, and installed apps show any 200 as sent.
  if (outcome === "retry" || (outcome === "nobody" && u.solo)) {
    return new Response(
      JSON.stringify({
        error: u.solo ? "None of your friends could be alerted" : "Your family could not be alerted",
        alerted: false,
      }),
      { status: 503, headers: { "Content-Type": "application/json" } }
    );
  }
  if (!checkIn) return recordFailedResponse();
  return markRequestsAndRespond(receiverId, familyId, checkIn, u.isBackfill, outcome === "reached");
}

/**
 * One immediate second try for a read that decides who is told: a single failed
 * query must not drop the owner or the texts from a request for help.
 */
async function readTwice<T extends { error: unknown }>(read: () => PromiseLike<T>): Promise<T> {
  const first = await read();
  return first.error ? await read() : first;
}

/**
 * Whether any of these people ever registered a phone. A dead token is retired
 * by the first attempt, so the next one finds nothing to send to and would
 * otherwise look like a family that never had a phone. Unreadable counts as yes.
 */
async function everHadADevice(userIds: string[]): Promise<boolean> {
  if (userIds.length === 0) return false;
  const { data, error } = await supabaseAdmin
    .from("push_tokens")
    .select("id")
    .in("user_id", userIds)
    .limit(1);
  return !!error || (data ?? []).length > 0;
}

async function sendUrgentAlert(
  u: UrgentResponse,
  checkIn: Record<string, unknown> | null,
  existingAlertId: string | null,
  path: string,
): Promise<UrgentOutcome> {
  const { receiverId, familyId, alertType, body } = u;
  const [family, viewers, receiver, settings] = await Promise.all([
    readTwice(() => supabaseAdmin.from("families").select("owner_id").eq("id", familyId).maybeSingle()),
    readTwice(() =>
      supabaseAdmin
        .from("family_members")
        .select("user_id")
        .eq("family_id", familyId)
        .eq("role", "viewer")
        .eq("status", "active")
    ),
    supabaseAdmin.from("users").select("display_name").eq("id", receiverId).maybeSingle(),
    readTwice(() =>
      supabaseAdmin
        .from("receiver_settings")
        .select("sms_escalation_enabled")
        .eq("family_member_id", u.membershipId)
        .maybeSingle()
    ),
  ]);
  for (const lookup of [family, viewers, receiver, settings]) {
    if (lookup.error) {
      logError("Urgent alert lookup failed, continuing", lookup.error.message, { path, userId: receiverId });
    }
  }

  const displayName = sanitizeDisplayName(receiver.data?.display_name || "A family member");
  const urgentText = buildUrgentAlertText(
    alertType,
    displayName,
    u.isBackfill ? formatOccurredAt(u.receiverTz, u.occurredAt.toISOString(), true) : null,
  );
  const title = urgentText.title;
  const message = u.solo ? friendUrgentMessage(urgentText.message) : urgentText.message;

  // occurred_at and reached are what planUrgentAlert reads on a repeat.
  const alertData: Record<string, unknown> = {
    checkin_id: checkIn?.id ?? null,
    latitude: body.latitude,
    longitude: body.longitude,
    distance_from_home_meters: u.distanceFromHome != null ? Math.round(u.distanceFromHome) : null,
    kid_response_type: body.kid_response_type,
    occurred_at: u.occurredAt.toISOString(),
  };
  let alertId = existingAlertId;
  if (!alertId) {
    const { data, error } = await supabaseAdmin
      .from("alerts")
      .insert({
        family_id: familyId,
        receiver_id: receiverId,
        type: alertType,
        title,
        message,
        data: alertData,
      })
      .select("id")
      .single();
    if (error) logError("Could not store urgent alert, sending anyway", error.message, { path, userId: receiverId });
    alertId = data?.id ?? null;
  }

  const custom = {
    ...(checkIn ? { checkin_id: String(checkIn.id) } : {}),
    ...(alertId ? { alert_id: alertId } : {}),
    receiver_id: receiverId,
  };
  const alertMessage = {
    apns: {
      aps: {
        alert: { title, body: message },
        sound: "urgent.caf",
        category: "URGENT_ALERT",
        "interruption-level": "critical" as const,
        "thread-id": `urgent-${familyId}`,
      },
      ...custom,
      type: alertType,
    },
    apnsOptions: { priority: 10 },
    // The Android app picks the urgent channel and its Call Now button from
    // `type`, and does not know "need_help" or "call_me": those fell through to
    // its low-priority family-update channel.
    fcm: buildFCMAlertPayload(title, message, {
      ...custom,
      type: "urgent_alert",
      response_type: alertType,
      notification_type: "urgent_alert",
    }),
    sms: buildUrgentSMS(message),
    email: { kind: "urgent" as const, title, text: message, receiverName: displayName, alertId },
  };

  // No checkin_request_id on the log rows: escalation-tick reads rows that carry
  // one as the missed-check-in alert, and would then not send it.
  const recipients = selectAlertRecipients(
    family.data?.owner_id,
    (viewers.data ?? []).map((v: { user_id: string }) => v.user_id),
    receiverId,
  );
  const { reached, emailedOnly, retryable, smsRefused, emailRefused } = await deliverAlert({
    recipients,
    // Only the app of someone who gets alerts about another family reads this: it says
    // that the alert isn't about their own.
    messageFor: ({ role }) => ({
      ...alertMessage,
      apns: { ...alertMessage.apns, recipient_role: role },
      fcm: { ...alertMessage.fcm, data: { ...alertMessage.fcm.data, recipient_role: role } },
    }),
    smsEnabled: settings.data?.sms_escalation_enabled === true,
    path,
  });

  const outcome = urgentOutcome({
    reached,
    emailedOnly,
    // A refused text or a retired phone will not work next time either, but the
    // 503 stays: the builds in the stores ignore `alerted`, so a 200 would tell
    // someone asking for help that their family knows.
    retryable: retryable || smsRefused || emailRefused || !!settings.error ||
      (reached === 0 && await everHadADevice(recipients.map((x) => x.userId))),
    recipientsUnknown: !!family.error || !!viewers.error,
  });

  if (alertId) {
    const { error } = await supabaseAdmin
      .from("alerts")
      .update({ data: { ...alertData, reached: outcome === "reached" } })
      .eq("id", alertId);
    if (error) logError("Could not store urgent alert outcome", error.message, { path, userId: receiverId });
  }
  return outcome;
}

/**
 * Insert a check-in. `created` is false when the unique index says the day and
 * slot are taken; `row` is then the row that holds them, if it can be found.
 */
async function recordCheckin(
  insertData: Record<string, unknown>,
): Promise<{ row: Record<string, unknown> | null; created: boolean; conflict: boolean }> {
  let { data, error } = await supabaseAdmin
    .from("checkins")
    .insert(insertData)
    .select()
    .single();

  // The edge deploy is not gated on the migration run, so this can reach
  // production before 00053 adds checkins.local_date. Never lose a check-in
  // over that: retry without the column (dedup then falls back to the caller's
  // lookup, exactly as before 00053).
  if (error && isMissingLocalDateColumn(error)) {
    const { local_date: _omitted, ...withoutLocalDate } = insertData;
    ({ data, error } = await supabaseAdmin
      .from("checkins")
      .insert(withoutLocalDate)
      .select()
      .single());
  }
  if (!error) return { row: data, created: true, conflict: false };
  if (error.code !== "23505") return { row: null, created: false, conflict: false };

  let winnerQuery = supabaseAdmin
    .from("checkins")
    .select()
    .eq("receiver_id", insertData.receiver_id as string)
    .eq("family_id", insertData.family_id as string)
    .eq("local_date", insertData.local_date as string);
  winnerQuery = insertData.slot_key != null
    ? winnerQuery.eq("slot_key", insertData.slot_key as string)
    : winnerQuery.is("slot_key", null);
  // Since 00055 an urgent row can share the day and slot; the routine one is
  // what an "I'm OK" collided with.
  const { data: rows } = await winnerQuery.limit(50);
  const winner = pickDuplicateOfRoutine((rows ?? []) as Record<string, unknown>[]);
  return { row: winner, created: false, conflict: true };
}

async function updateBattery(receiverId: string, level: number | undefined): Promise<void> {
  if (level == null) return;
  await supabaseAdmin
    .from("users")
    .update({ last_battery_level: level, last_seen_at: new Date().toISOString() })
    .eq("id", receiverId);
}

function recordFailedResponse(): Response {
  return new Response(
    JSON.stringify({ error: "Failed to record check-in" }),
    { status: 500, headers: { "Content-Type": "application/json" } }
  );
}

/** PostgREST's "column not in schema cache" (PGRST204) or Postgres 42703. */
function isMissingLocalDateColumn(error: { code?: string; message?: string }): boolean {
  return (error.code === "PGRST204" || error.code === "42703") &&
    (error.message ?? "").includes("local_date");
}

async function markRequestsAndRespond(
  receiverId: string,
  familyId: string,
  checkIn: Record<string, unknown>,
  isBackfill = false,
  /** Urgent responses only: whether anyone in the family was told. */
  alerted?: boolean,
  replay?: { occurredAt: Date; slotKey: string | null },
): Promise<Response> {
  // A backfill answers a day that is already over, so it resolves nothing that
  // is live right now. Clearing today's pending request or ending today's
  // escalation on the strength of a three-day-old tap is precisely the false
  // "they're fine" this whole change exists to remove (US-IOS147).
  // Nor does a request for help that nobody received: escalation is then the
  // only thing still trying to reach someone.
  if (!isBackfill && alerted !== false) {
    // Mark pending requests for this receiver+family as checked_in: all of them
    // for a live check-in, only the ones it answers for a replayed one.
    let answered: string[] | null = null;
    let stillWaiting = false;
    if (replay) {
      const { data: pending, error } = await supabaseAdmin
        .from("checkin_requests")
        .select("id, type, slot_key, created_at")
        .eq("receiver_id", receiverId)
        .eq("family_id", familyId)
        .eq("status", "pending");
      if (error) {
        // Left open, the family may be asked about a check-in that was made.
        // Closed, they may never hear about one that was not.
        logError("Pending requests unreadable, leaving them open", error.message, {
          path: "/process-checkin-response", userId: receiverId,
        });
      }
      const requests = (pending ?? []) as PendingRequest[];
      answered = requests
        .filter((r) => replayAnswersRequest(r, replay.occurredAt, replay.slotKey))
        .map((r) => r.id);
      stillWaiting = !!error || answered.length < requests.length;
    }
    if (answered === null || answered.length > 0) {
      let update = supabaseAdmin
        .from("checkin_requests")
        .update({
          status: "checked_in",
          responded_at: new Date().toISOString(),
        })
        .eq("receiver_id", receiverId)
        .eq("family_id", familyId)
        .eq("status", "pending");
      if (answered) update = update.in("id", answered);
      await update;
    }

    // The escalation is resolved — end any running owner Live Activity now so a
    // closed-app owner's Lock Screen stops showing a stale "Overdue" timer
    // (US-IOS127). Best-effort; never blocks/fails the check-in response.
    if (!stillWaiting) await endEscalationLiveActivities(familyId, receiverId);
  }

  // `backfilled` and `alerted` are additive response fields. Swift's Decodable and the Android
  // adapters both ignore unknown keys, so shipped clients are unaffected.
  return new Response(
    JSON.stringify({
      success: true,
      checkin: checkIn,
      backfilled: isBackfill,
      ...(alerted === undefined ? {} : { alerted }),
    }),
    { headers: { "Content-Type": "application/json" } }
  );
}
