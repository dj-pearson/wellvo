/**
 * One email to one person, if they want it (TOP-012): looks up the confirmed
 * address, sends each email at most once, records what happened in email_events,
 * and adds the unsubscribe link and headers.
 */

import { supabaseAdmin } from "./supabase.ts";
import { emailConfig, sendEmail } from "./email.ts";
import type { EmailConfig } from "./email.ts";
import { linkUrl, UNSUBSCRIBE_LINK_MS } from "./email-links.ts";
import type { EmailCategory } from "./email-links.ts";
import { html } from "./html.ts";
import { logError, logInfo } from "./logger.ts";
import type { SendResult } from "./alert-fanout.ts";

/** Plain text throughout: it is escaped here, where it becomes HTML. */
export interface EmailContent {
  subject: string;
  paragraphs: string[];
  button?: { label: string; url: string; note: string };
}

export interface EmailEvent {
  id: string;
  created_at: string;
}

export interface TrackedEmail {
  userId: string;
  category: EmailCategory;
  kind: string;
  /** Names this email. A second send with the same key does nothing once one was accepted. */
  dedupeKey: string;
  alertId?: string | null;
  checkinRequestId?: string | null;
  /**
   * `event` is null when it could not be stored: leave out links that need it.
   * Take any date from it, not from the clock, so a retry sends the same bytes.
   */
  compose(event: EmailEvent | null, config: EmailConfig): Promise<EmailContent>;
}

const WHY: Record<EmailCategory, string> = {
  safety_alerts: "You get this because you turned on email alerts in Daily OK.",
  lifecycle: "You get this because you have a Daily OK account.",
};
const UNSUBSCRIBE: Record<EmailCategory, string> = {
  safety_alerts: "Stop alert emails",
  lifecycle: "Stop setup and account emails",
};

/** PostgREST and Postgres for "no such function" and "no such table". */
const NOT_MIGRATED = new Set(["PGRST202", "PGRST205", "42883", "42P01"]);

/**
 * Null when this person gets no such email: email is off, migration 00062 has
 * not run, they do not want it, or their address is not confirmed.
 */
export async function sendTrackedEmail(email: TrackedEmail): Promise<SendResult | null> {
  const config = emailConfig();
  if (!config) {
    logInfo("Email skipped: not configured", { userId: email.userId });
    return null;
  }

  const { data: address, error: lookupError } = await supabaseAdmin.rpc("email_address_for", {
    p_user_id: email.userId,
    p_category: email.category,
  });
  if (lookupError) {
    if (NOT_MIGRATED.has(lookupError.code)) {
      logInfo("Email skipped: migration 00062 has not run", { userId: email.userId });
      return null;
    }
    return { success: false, reason: `address lookup failed: ${lookupError.message}` };
  }
  if (!address) return null;

  const event = await openEvent(email);
  if (event?.status === "sent") return { success: true };

  const content = await email.compose(event, config);
  const unsubscribeUrl = await linkUrl(config, {
    action: "unsubscribe",
    id: email.userId,
    category: email.category,
    expiresAt: (event ? Date.parse(event.created_at) : Date.now()) + UNSUBSCRIBE_LINK_MS,
  });
  const result = await sendEmail({
    to: address,
    subject: content.subject,
    ...renderEmail(content, email.category, unsubscribeUrl),
    headers: {
      "List-Unsubscribe": `<${unsubscribeUrl}>`,
      "List-Unsubscribe-Post": "List-Unsubscribe=One-Click",
    },
    idempotencyKey: email.dedupeKey,
  });
  if (event) await closeEvent(event.id, result);
  return { success: result.success, reason: result.error, final: result.final };
}

/**
 * The row for this email, new or from an earlier attempt. Null when it could not
 * be stored. The email still goes out then: the provider drops a repeat too.
 */
async function openEvent(email: TrackedEmail): Promise<(EmailEvent & { status: string }) | null> {
  const columns = "id, created_at, status";
  const { data, error } = await supabaseAdmin
    .from("email_events")
    .insert({
      user_id: email.userId,
      category: email.category,
      kind: email.kind,
      dedupe_key: email.dedupeKey,
      alert_id: email.alertId ?? null,
      checkin_request_id: email.checkinRequestId ?? null,
    })
    .select(columns)
    .single();
  if (!error) return data;
  let problem = error;
  if (error.code === "23505") {
    const earlier = await supabaseAdmin
      .from("email_events")
      .select(columns)
      .eq("dedupe_key", email.dedupeKey)
      .single();
    if (!earlier.error) return earlier.data;
    problem = earlier.error;
  }
  logError("Could not record an email, sending it anyway", problem.message, { userId: email.userId });
  return null;
}

async function closeEvent(id: string, result: { success: boolean; id?: string; error?: string }): Promise<void> {
  const { error } = await supabaseAdmin
    .from("email_events")
    .update(
      result.success
        ? {
          status: "sent",
          provider_message_id: result.id ?? null,
          error_message: null,
          sent_at: new Date().toISOString(),
        }
        : { status: "failed", error_message: (result.error ?? "unknown error").slice(0, 500) },
    )
    .eq("id", id)
    // A slow attempt that failed must not overwrite one that was accepted.
    .neq("status", "sent");
  if (error) logError("Could not record an email's outcome", error.message, { email_event: id });
}

export function renderEmail(
  content: EmailContent,
  category: EmailCategory,
  unsubscribeUrl: string,
): { html: string; text: string } {
  const { paragraphs, button } = content;
  const body = html`<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>${content.subject}</title></head>
<body style="margin:0;padding:24px;background:#ffffff;color:#1c2b22;font:17px/1.5 Helvetica,Arial,sans-serif">
<div style="max-width:560px">
${paragraphs.map((p) => html`<p style="margin:0 0 16px">${p}</p>`)}
${
    button && html`<p style="margin:24px 0 8px"><a href="${button.url}" style="display:inline-block;padding:14px 22px;background:#1b7f46;color:#ffffff;text-decoration:none;border-radius:8px;font-weight:bold">${button.label}</a></p>
<p style="margin:0 0 24px;font-size:15px;color:#4a5b50">${button.note}</p>`
  }
<p style="margin:32px 0 0;font-size:14px;color:#4a5b50">${WHY[category]} <a href="${unsubscribeUrl}" style="color:#4a5b50">${UNSUBSCRIBE[category]}</a></p>
</div>
</body>
</html>`;
  const text = [
    ...paragraphs,
    ...(button ? [`${button.label}: ${button.url}`, button.note] : []),
    `${WHY[category]} ${UNSUBSCRIBE[category]}: ${unsubscribeUrl}`,
  ].join("\n\n");
  return { html: body.value, text };
}
