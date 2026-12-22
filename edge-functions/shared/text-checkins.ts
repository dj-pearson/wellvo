/**
 * Receivers who check in by text (TOP-015, migration 00064): whether someone is one,
 * and their prompts. Off unless TEXT_CHECKINS_ENABLED is "true"; then nothing here
 * touches the database.
 */

import { supabaseAdmin } from "./supabase.ts";
import { logError, logWarn } from "./logger.ts";
import { sendSMS } from "./sms.ts";
import { isNotMigrated } from "./sms-opt-out.ts";
import { buildPromptText } from "./sms-copy.ts";
import { buildPromptLogRow } from "./escalation-outcome.ts";
import type { ChannelFailure } from "./alert-fanout.ts";

export function textCheckinsEnabled(): boolean {
  return Deno.env.get("TEXT_CHECKINS_ENABLED")?.trim().toLowerCase() === "true";
}

export interface TextChannel {
  /** The number that agreed to be texted. */
  phone: string;
  /** False after STOP. */
  active: boolean;
  ownerName: string | null;
}

/** "unknown" when the database could not be asked. */
export async function textChannelFor(receiverId: string, familyId: string): Promise<TextChannel | "app" | "unknown"> {
  if (!textCheckinsEnabled()) return "app";
  const { data, error } = await supabaseAdmin.rpc("text_channel_for", {
    p_receiver_id: receiverId,
    p_family_id: familyId,
  });
  if (error) {
    if (isNotMigrated(error)) return "app";
    logWarn("Could not read how someone checks in", { error: error.message, userId: receiverId });
    return "unknown";
  }
  if (!data) return "app";
  return { phone: data.phone ?? "", active: data.active === true && !!data.phone, ownerName: data.owner_name ?? null };
}

/**
 * Text one prompt and record it. A push is repeated until the device confirms it. A
 * text has no such confirmation, so one that Twilio took is not sent again, and
 * neither is one it will never take.
 */
export async function sendTextPrompt(
  channel: TextChannel,
  prompt: {
    receiverId: string;
    requestId: string | null;
    type: "scheduled" | "on_demand";
    /** The log row a retry is for. */
    retryLogId?: string;
  },
): Promise<{ failure: ChannelFailure | null; recorded: boolean }> {
  const { receiverId, requestId, retryLogId } = prompt;
  if (requestId && !retryLogId) {
    // The outbox repeats a call it got no answer to.
    const { data } = await supabaseAdmin
      .from("notification_log")
      .select("id")
      .eq("checkin_request_id", requestId)
      .eq("type", "checkin_reminder")
      .eq("status", "sent")
      .limit(1);
    if (data?.length) return { failure: null, recorded: true };
  }

  let failure: ChannelFailure | null = null;
  if (!channel.active) {
    failure = { reason: "SMS: the recipient replied STOP", retryable: false, smsRefused: true };
  } else {
    const sent = await sendSMS(channel.phone, buildPromptText(channel.ownerName, prompt.type));
    if (!sent.success) {
      failure = { reason: `SMS failed: ${sent.error}`, retryable: !sent.final, smsRefused: sent.final };
    }
  }

  const row = buildPromptLogRow(receiverId, requestId, failure, Date.now());
  const again = failure?.retryable === true;
  const log = supabaseAdmin.from("notification_log");
  const { error } = retryLogId
    // The retry job has already set when to try next.
    ? await log
      .update({ status: row.status, error_message: row.error_message, ...(again ? {} : { next_retry_at: null }) })
      .eq("id", retryLogId)
    : await log.insert({ ...row, next_retry_at: again ? row.next_retry_at : null });
  if (error) logError("Could not record check-in text", error.message, { userId: receiverId });
  return { failure, recorded: !error };
}

/** Prompts go to the app from now on. Best effort: they are in the family either way. */
export async function moveToApp(familyId: string, userId: string): Promise<boolean> {
  if (!textCheckinsEnabled()) return false;
  const { data, error } = await supabaseAdmin.rpc("move_text_receiver_to_app", {
    p_family_id: familyId,
    p_user_id: userId,
  });
  if (error && !isNotMigrated(error)) logWarn("Could not move someone from texts to the app", { error: error.message, userId });
  return data === true;
}
