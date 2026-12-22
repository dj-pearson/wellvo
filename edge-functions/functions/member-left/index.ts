/**
 * POST /member-left { notice_id }: tell the owner that someone in their family has
 * left Daily OK (TOP-026).
 *
 * delete_user_account() (migration 00069) posts this when the deletion commits, and
 * a job posts it again until the notice is gone. So a notice is deleted here once the
 * owner has it, and left alone otherwise.
 *
 * Says that they left and what it changes for the owner, never why or how.
 */

import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { pushToDevices } from "../../shared/alert-fanout.ts";
import { sendPushNotification } from "../../shared/apns.ts";
import { buildFCMAlertPayload, sendFCMNotification } from "../../shared/fcm.ts";
import { deactivatePushToken } from "../../shared/push-tokens.ts";
import { sendTrackedEmail } from "../../shared/email-delivery.ts";
import { endLiveActivities } from "../../shared/live-activity.ts";
import { sendSMS } from "../../shared/sms.ts";
import { logError, logInfo, logWarn } from "../../shared/logger.ts";
import { isValidUUID, sanitizeDisplayName } from "../../shared/validation.ts";

const PATH = "/member-left";

/** What claim_departure_notice() answers when there is something to send. */
interface Departure {
  owner_id: string;
  name: string;
  role: "receiver" | "viewer" | "owner";
  /** The owner checks in themselves, and the person who left was to be alerted. */
  solo: boolean;
  sms_enabled: boolean;
  live_activity_tokens: string[];
}

/** What one channel did. "retry" is worth another attempt. */
type Outcome = "sent" | "none" | "failed" | "retry";

export function departureText({ name: rawName, role, solo }: Pick<Departure, "name" | "role" | "solo">): {
  title: string;
  body: string;
} {
  const name = sanitizeDisplayName(rawName) || "A family member";
  const change = role === "receiver"
    ? "They won't be asked to check in any more, and you won't get alerts about them."
    : solo
    ? "They won't be alerted any more if you miss a check-in."
    : "They won't get your family's alerts any more.";
  return { title: `${name} has left Daily OK`, body: change };
}

export async function handleMemberLeft(req: Request, _auth: AuthResult): Promise<Response> {
  const noticeId = (await req.json().catch(() => null))?.notice_id;
  if (typeof noticeId !== "string" || !isValidUUID(noticeId)) {
    return Response.json({ error: "A valid notice_id is required" }, { status: 400 });
  }

  const { data, error } = await supabaseAdmin.rpc("claim_departure_notice", { p_notice_id: noticeId });
  if (error || !data) {
    logError("Could not read a departure notice", error?.message ?? "no answer", { path: PATH, notice_id: noticeId });
    return Response.json({ error: "Could not read the notice" }, { status: 503 });
  }
  if (data.status !== "send") return Response.json({ sent: false, reason: data.status });
  const departure = data as Departure;

  const [push, email] = await Promise.all([
    pushOwner(departure, noticeId),
    emailOwner(departure, noticeId),
    endTimers(departure.live_activity_tokens),
  ]);
  const sms = push !== "sent" && departure.sms_enabled ? await textOwner(departure) : "none";

  const fields = { path: PATH, notice_id: noticeId, push, email, sms };
  // An inbox can go unread for hours, so the phone is still worth another try. The
  // email itself is not sent twice.
  const told = push === "sent" || sms === "sent" || (email === "sent" && push !== "retry" && sms !== "retry");
  if (!told) {
    logWarn("The owner does not know yet that someone left", fields);
    return Response.json({ error: "Not delivered yet", push, email, sms }, { status: 503 });
  }
  const { error: deleteError } = await supabaseAdmin.from("departure_notices").delete().eq("id", noticeId);
  // The job will tell the owner again, so it is worth knowing about.
  if (deleteError) logError("Could not delete a departure notice", deleteError.message, fields);
  else logInfo("The owner was told that someone left", fields);
  return Response.json({ sent: true, push, email, sms });
}

async function pushOwner(departure: Departure, noticeId: string): Promise<Outcome> {
  const { data: tokens, error } = await supabaseAdmin
    .from("push_tokens")
    .select("token, platform")
    .eq("user_id", departure.owner_id)
    .eq("is_active", true);
  if (error) return "retry";
  if (!tokens?.length) return "none";

  const { title, body } = departureText(departure);
  const { failure } = await pushToDevices(
    tokens,
    (t) =>
      t.platform === "android"
        ? sendFCMNotification(t.token, buildFCMAlertPayload(title, body, { type: "member_left" }))
        : sendPushNotification(
          t.token,
          {
            aps: {
              alert: { title, body },
              sound: "default",
              // Nobody is checking on them from now on.
              "interruption-level": departure.role === "receiver" ? "time-sensitive" : "active",
            },
            type: "member_left",
          },
          { priority: 10, collapseId: `member-left-${noticeId}` },
        ),
    (t) => deactivatePushToken(t, departure.owner_id),
  );
  if (!failure) return "sent";
  return failure.retryable ? "retry" : "failed";
}

/** The part that lasts: a notification that was swiped away is gone. */
async function emailOwner(departure: Departure, noticeId: string): Promise<Outcome> {
  try {
    const { title, body } = departureText(departure);
    const result = await sendTrackedEmail({
      userId: departure.owner_id,
      category: "lifecycle",
      kind: "member_left",
      dedupeKey: `member_left/${noticeId}`,
      compose: () => Promise.resolve({ subject: title, paragraphs: [`${title}. ${body}`] }),
    });
    if (!result) return "none";
    if (result.success) return "sent";
    return result.final ? "failed" : "retry";
  } catch (error) {
    logError("Departure email failed", error, { path: PATH });
    return "retry";
  }
}

async function textOwner(departure: Departure): Promise<Outcome> {
  const { data, error } = await supabaseAdmin
    .from("users")
    .select("phone")
    .eq("id", departure.owner_id)
    .maybeSingle();
  if (error) return "retry";
  if (!data?.phone) return "none";
  const { title, body } = departureText(departure);
  const result = await sendSMS(data.phone, `Daily OK: ${title}. ${body} Reply STOP to opt out.`);
  if (result.success) return "sent";
  return result.final ? "failed" : "retry";
}

/** An "Overdue" timer about someone who left would run on for hours. */
async function endTimers(tokens: string[]): Promise<void> {
  if (!tokens?.length) return;
  try {
    await endLiveActivities(tokens);
  } catch (error) {
    logError("Could not end a Live Activity of someone who left", error, { path: PATH });
  }
}
