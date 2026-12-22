/**
 * alert-fanout.ts wired to APNs, FCM, Twilio, email and the database (TOP-001,
 * TOP-012).
 */

import { supabaseAdmin } from "./supabase.ts";
import { sendPushNotification } from "./apns.ts";
import type { APNsPayload } from "./apns.ts";
import { sendFCMNotification } from "./fcm.ts";
import type { FCMPayload } from "./fcm.ts";
import { sendSMS } from "./sms.ts";
import { logError, logWarn } from "./logger.ts";
import { deactivatePushToken } from "./push-tokens.ts";
import { sendAlertEmail } from "./alert-email.ts";
import type { AlertEmail } from "./alert-email.ts";
import { fanOutAlert } from "./alert-fanout.ts";
import type { AlertRecipient, FanOutResult } from "./alert-fanout.ts";

export interface AlertMessage {
  apns: APNsPayload;
  apnsOptions?: { priority?: number; collapseId?: string };
  fcm: FCMPayload;
  sms: string;
  /** Goes to the recipients who turned alert emails on. Omit for none. */
  email?: AlertEmail;
}

export async function deliverAlert(options: {
  recipients: AlertRecipient[];
  /** Per recipient, because owners and viewers are not always told the same. */
  messageFor: (recipient: AlertRecipient) => AlertMessage;
  /** The receiver's sms_escalation_enabled. */
  smsEnabled: boolean;
  checkinRequestId?: string | null;
  /** Rows an earlier attempt left, by user id: updated instead of adding another. */
  existingRowIds?: Map<string, string>;
  /** Users whose email an earlier attempt sent: counts as sent, not sent again. */
  alreadyEmailed?: ReadonlySet<string>;
  /** The caller decides whether reaching nobody is an error. */
  callerReportsFailure?: boolean;
  /** The recipient checks in by text (TOP-015): this number and nothing else. */
  textTo?: string;
  path: string;
}): Promise<FanOutResult> {
  const { recipients, messageFor, smsEnabled, existingRowIds, path } = options;
  const result = await fanOutAlert(recipients, {
    async getPushTokens(userId) {
      if (options.textTo) return [];
      const { data, error } = await supabaseAdmin
        .from("push_tokens")
        .select("token, platform")
        .eq("user_id", userId)
        .eq("is_active", true);
      if (error) throw new Error(error.message);
      return data ?? [];
    },
    sendPush(token, recipient) {
      const message = messageFor(recipient);
      return token.platform === "android"
        ? sendFCMNotification(token.token, message.fcm)
        : sendPushNotification(token.token, message.apns, message.apnsOptions);
    },
    deactivateToken: deactivatePushToken,
    async getPhone(userId) {
      if (options.textTo) return options.textTo;
      const { data, error } = await supabaseAdmin
        .from("users")
        .select("phone")
        .eq("id", userId)
        .maybeSingle();
      if (error) throw new Error(error.message);
      return data?.phone ?? null;
    },
    async sendSMS(phone, recipient) {
      const sms = await sendSMS(phone, messageFor(recipient).sms);
      return { success: sms.success, reason: sms.error, final: sms.final };
    },
    sendEmail(recipient) {
      if (options.alreadyEmailed?.has(recipient.userId)) return Promise.resolve({ success: true });
      const { email } = messageFor(recipient);
      return email ? sendAlertEmail(recipient, email) : Promise.resolve(null);
    },
    async writeLog(row) {
      const rowId = existingRowIds?.get(row.user_id);
      const log = supabaseAdmin.from("notification_log");
      const { error } = rowId
        ? await log.update({
          status: row.status,
          error_message: row.error_message,
          sent_at: new Date().toISOString(),
        }).eq("id", rowId)
        : await log.insert(row);
      if (error) {
        logError("Could not record alert outcome", error.message, { path, userId: row.user_id });
      }
    },
  }, { sms: smsEnabled, checkinRequestId: options.checkinRequestId });

  // An empty list is no news to a caller that works out who is left to tell.
  if (result.reached === 0 && (recipients.length > 0 || !options.callerReportsFailure)) {
    const reasons = result.rows.map((r) => r.error_message).join(" | ");
    const fields = { path, recipients: recipients.length };
    if (options.callerReportsFailure) logWarn("Alert reached nobody", { ...fields, error: reasons });
    else logError("Alert reached nobody", reasons, fields);
  }
  return result;
}
