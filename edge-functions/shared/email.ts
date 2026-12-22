/**
 * Sending one email (TOP-012). Resend sits behind EmailProvider, so changing
 * provider touches this file only.
 *
 * Most callers want sendTrackedEmail in email-delivery.ts, which also checks the
 * person's preference, records the send and adds the unsubscribe link.
 */

import { logInfo, logWarn } from "./logger.ts";

export interface EmailMessage {
  to: string;
  subject: string;
  html: string;
  text: string;
  headers?: Record<string, string>;
  /** Two sends with the same key within a day are one email. */
  idempotencyKey: string;
}

export interface EmailResult {
  success: boolean;
  /** The provider's id for the message. */
  id?: string;
  error?: string;
  /** Sending the same email again would fail the same way. */
  final?: boolean;
}

export interface EmailProvider {
  send(message: EmailMessage): Promise<EmailResult>;
}

export interface EmailConfig {
  provider: EmailProvider;
  linkSecret: string;
  /** Where links in emails point: this server's public address. */
  linkBaseUrl: string;
}

/** Under the 10 seconds an alert channel gets, so the outcome is still recorded. */
const REQUEST_TIMEOUT_MS = 7_000;

const REQUIRED = ["RESEND_API_KEY", "EMAIL_FROM", "EMAIL_LINK_SECRET"] as const;

const env = (name: string) => Deno.env.get(name)?.trim() || "";

/** Null until every required variable is set. */
export function emailConfig(): EmailConfig | null {
  if (REQUIRED.some((name) => !env(name))) return null;
  return {
    provider: resend(env("RESEND_API_KEY"), env("EMAIL_FROM"), env("RESEND_API_URL") || "https://api.resend.com"),
    linkSecret: env("EMAIL_LINK_SECRET"),
    linkBaseUrl: (env("EMAIL_LINK_BASE_URL") || "https://functions.dailyok.net").replace(/\/+$/, ""),
  };
}

/** Called once when the server starts. */
export function reportEmailConfig(): void {
  const missing = REQUIRED.filter((name) => !env(name));
  if (missing.length === 0) logInfo("Email is on");
  // None set is a choice; some set is probably a mistake.
  else (missing.length === REQUIRED.length ? logInfo : logWarn)(`Email is off: ${missing.join(", ")} not set`);
}

/** Does nothing but log when email is not configured. Never throws. */
export async function sendEmail(message: EmailMessage): Promise<EmailResult> {
  const config = emailConfig();
  if (!config) {
    logInfo("Email not sent: not configured");
    return { success: false, error: "email not configured", final: true };
  }
  try {
    return await config.provider.send(message);
  } catch (error) {
    return { success: false, error: error instanceof Error ? error.message : String(error) };
  }
}

/** https://resend.com/docs/api-reference/emails/send-email */
function resend(apiKey: string, from: string, apiUrl: string): EmailProvider {
  return {
    async send(message) {
      const response = await fetch(`${apiUrl}/emails`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${apiKey}`,
          "Content-Type": "application/json",
          "Idempotency-Key": message.idempotencyKey,
        },
        body: JSON.stringify({
          from,
          to: [message.to],
          subject: message.subject,
          html: message.html,
          text: message.text,
          headers: message.headers,
        }),
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      const body = await response.json().catch(() => ({}));
      if (response.ok) return { success: true, id: body.id };
      return {
        success: false,
        error: `${body.name ?? "error"} (HTTP ${response.status}): ${body.message ?? "no details"}`,
        final: isFinal(response.status, body),
      };
    },
  };
}

/**
 * https://resend.com/docs/api-reference/errors. Only what is wrong with this
 * email. A bad key, an unverified domain, a quota or an outage can be fixed
 * while the alert is still being retried.
 */
function isFinal(status: number, body: { name?: string; message?: string }): boolean {
  if (status === 400 || status === 422) return !/api key/i.test(body.message ?? "");
  return status === 409 && body.name === "invalid_idempotent_request";
}
