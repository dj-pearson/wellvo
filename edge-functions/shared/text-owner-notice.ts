/** Telling the owner what the person they check on by text has decided (TOP-015). */

import { supabaseAdmin } from "./supabase.ts";
import { logError, logWarn } from "./logger.ts";
import { deliverAlert } from "./alert-delivery.ts";
import type { AlertMessage } from "./alert-delivery.ts";
import { buildFCMAlertPayload } from "./fcm.ts";
import { sendNotificationToUser } from "./send-notification.ts";
import { sanitizeDisplayName } from "./validation.ts";

export interface OwnerNotice {
  consent_id: string;
  family_id: string;
  owner_id: string;
  owner_name: string | null;
  name: string;
  /** Null for someone who is not in the family. */
  user_id: string | null;
  /** The owner's SMS alerts are on. */
  sms_enabled?: boolean;
  /** False when START left them without check-ins: paused, or no subscription. */
  checkins_on?: boolean;
  stopped_at?: string | null;
}

type NoticeKind = "stopped" | "resumed" | "agreed" | "declined" | "no_room";

const PATH = "/twilio-inbound";

export function ownerNoticeText(kind: NoticeKind, rawName: string, checkinsOn = true): { title: string; text: string } {
  const name = sanitizeDisplayName(rawName) || "Your family member";
  switch (kind) {
    case "stopped":
      return {
        title: "Check-ins have stopped",
        text: `${name} replied STOP, so check-ins by text have stopped and you won't be alerted if something is ` +
          `wrong. They can text START to turn them on again.`,
      };
    case "resumed":
      if (!checkinsOn) {
        return {
          title: "Check-ins are still off",
          text: `${name} replied START, so we can text them again, but their check-ins are turned off. ` +
            `Turn them on in the app.`,
        };
      }
      return { title: "Check-ins are on again", text: `${name} replied START. Daily check-ins by text continue.` };
    case "agreed":
      return { title: `${name} said yes`, text: `${name} agreed to check in by text. We'll text them every day.` };
    case "declined":
      return { title: `${name} said no`, text: `${name} doesn't want to check in by text. We won't text them again.` };
    case "no_room":
      return {
        title: `No room for ${name}`,
        text: `${name} agreed to check in by text, but your plan has no free place. Nobody is checking on them yet.`,
      };
  }
}

/** Never throws: what they asked for has been done, whether or not the owner hears of it. */
export async function tellOwner(kind: NoticeKind, notice: OwnerNotice): Promise<void> {
  const { title, text } = ownerNoticeText(kind, notice.name, notice.checkins_on !== false);
  const type = `text_checkins_${kind}`;
  try {
    let alertId = kind === "stopped" ? await storedStopAlert(notice, type) : null;
    if (!alertId && notice.user_id && (kind === "stopped" || kind === "resumed")) {
      const { data, error } = await supabaseAdmin
        .from("alerts")
        .insert({ family_id: notice.family_id, receiver_id: notice.user_id, type, title, message: text })
        .select("id")
        .single();
      if (error) logWarn("Could not store a notice for the owner", { path: PATH, error: error.message });
      alertId = data?.id ?? null;
    }
    const custom = { type, ...(notice.user_id ? { receiver_id: notice.user_id } : {}) };
    const message: AlertMessage = {
      apns: {
        aps: {
          alert: { title, body: text },
          sound: "default",
          "interruption-level": kind === "stopped" ? "time-sensitive" : "active",
          "thread-id": `text-checkins-${notice.family_id}`,
        },
        ...custom,
      },
      apnsOptions: { priority: 10 },
      fcm: buildFCMAlertPayload(title, text, custom),
      sms: `Daily OK: ${text} Reply STOP to opt out.`,
      email: { kind: "urgent", title, text, receiverName: sanitizeDisplayName(notice.name), alertId },
    };

    let told: boolean;
    if (kind === "stopped") told = await tellAboutStop(notice, message);
    else told = (await sendNotificationToUser(notice.owner_id, message.apns, message.fcm, message.apnsOptions)).sent > 0;
    // The notice stays due until it got through, except the good news, which the
    // dashboard shows anyway.
    if (told || kind !== "stopped") await markTold(notice.consent_id);
  } catch (error) {
    logError("Could not tell the owner about a text", error, { path: PATH, kind, userId: notice.owner_id });
  }
}

/** The row an earlier attempt at the same notice stored. */
async function storedStopAlert(notice: OwnerNotice, type: string): Promise<string | null> {
  if (!notice.stopped_at) return null;
  const { data } = await supabaseAdmin
    .from("alerts")
    .select("id")
    .eq("family_id", notice.family_id)
    .eq("receiver_id", notice.user_id)
    .eq("type", type)
    .gte("created_at", notice.stopped_at)
    .limit(1);
  return data?.[0]?.id ?? null;
}

/**
 * On every channel the owner has. Only once it is on their phone is a check-in that
 * was already due called off. If it is not, escalation goes on, and tells them that way.
 */
async function tellAboutStop(notice: OwnerNotice, message: AlertMessage): Promise<boolean> {
  let emailed = false;
  for (let attempt = 0; attempt < 2; attempt++) {
    const result = await deliverAlert({
      recipients: [{ userId: notice.owner_id, role: "owner" }],
      messageFor: () => message,
      smsEnabled: notice.sms_enabled === true,
      alreadyEmailed: emailed ? new Set([notice.owner_id]) : undefined,
      callerReportsFailure: true,
      path: PATH,
    });
    emailed ||= result.emailedOnly > 0;
    if (result.reached > result.emailedOnly) {
      const { error } = await supabaseAdmin
        .from("checkin_requests")
        .update({ status: "expired" })
        .eq("receiver_id", notice.user_id)
        .eq("family_id", notice.family_id)
        .eq("status", "pending");
      if (error) logWarn("Could not call off an open check-in", { path: PATH, error: error.message });
      return true;
    }
    if (!result.retryable) break;
  }
  if (!emailed) {
    logError("A receiver stopped their texts and the owner could not be told", null, {
      path: PATH,
      userId: notice.owner_id,
    });
  }
  return emailed;
}

async function markTold(consentId: string): Promise<void> {
  const { error } = await supabaseAdmin
    .from("sms_consents")
    .update({ owner_told_at: new Date().toISOString() })
    .eq("id", consentId);
  if (error) logWarn("Could not record that the owner was told", { path: PATH, error: error.message });
}
