/**
 * SMS client using Twilio API.
 * Used as a fallback escalation channel when push notifications fail
 * or as an additional alert for critical escalation steps.
 */

import { hasOptedOut } from "./sms-opt-out.ts";

const TWILIO_ACCOUNT_SID = Deno.env.get("TWILIO_ACCOUNT_SID") || "";
const TWILIO_AUTH_TOKEN = Deno.env.get("TWILIO_AUTH_TOKEN") || "";
const TWILIO_FROM_NUMBER = Deno.env.get("TWILIO_FROM_NUMBER") || "";
// Preferred sender for A2P 10DLC: routes through the approved campaign's sender pool.
// When set, takes precedence over TWILIO_FROM_NUMBER.
const TWILIO_MESSAGING_SERVICE_SID = Deno.env.get("TWILIO_MESSAGING_SERVICE_SID") || "";

const hasSender = !!(TWILIO_MESSAGING_SERVICE_SID || TWILIO_FROM_NUMBER);

if (!TWILIO_ACCOUNT_SID || !TWILIO_AUTH_TOKEN || !hasSender) {
  console.warn(
    JSON.stringify({
      timestamp: new Date().toISOString(),
      level: "warn",
      message: "Twilio SMS credentials not configured. SMS escalation will be disabled. Set TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, and either TWILIO_MESSAGING_SERVICE_SID (preferred) or TWILIO_FROM_NUMBER.",
    })
  );
}

export interface SMSResult {
  success: boolean;
  sid?: string;
  error?: string;
  /** Sending the same text again would fail the same way. */
  final?: boolean;
  /** Twilio's own error code, when it gave one. */
  code?: number;
}

/** The recipient replied STOP. */
export const TWILIO_OPTED_OUT = 21610;

/**
 * Twilio codes (https://www.twilio.com/docs/api/errors) that name this number or
 * our reach to it, so a retry minutes later gets the same answer. Anything else,
 * throttling and outages included, stays retryable.
 */
const FINAL_TWILIO_CODES = new Set([
  21211, // invalid 'To' number
  21217, // not a valid phone number
  21265, // 'To' is a short code
  21408, // region not enabled on the account
  TWILIO_OPTED_OUT,
  21612, // no route from our sender to this number
  21614, // not a mobile number
  21635, // a landline
]);

export async function sendSMS(to: string, body: string): Promise<SMSResult> {
  if (!TWILIO_ACCOUNT_SID || !TWILIO_AUTH_TOKEN || !hasSender) {
    console.warn("SMS: Twilio credentials not configured, skipping SMS");
    return { success: false, error: "Twilio not configured", final: true };
  }

  // Normalize phone number
  const normalizedTo = normalizePhone(to);
  if (!normalizedTo) {
    return { success: false, error: "Invalid phone number", final: true };
  }
  if (await hasOptedOut(normalizedTo)) {
    return { success: false, error: "The recipient replied STOP", final: true, code: TWILIO_OPTED_OUT };
  }

  const url = `https://api.twilio.com/2010-04-01/Accounts/${TWILIO_ACCOUNT_SID}/Messages.json`;
  const auth = btoa(`${TWILIO_ACCOUNT_SID}:${TWILIO_AUTH_TOKEN}`);

  const formData = new URLSearchParams();
  formData.append("To", normalizedTo);
  if (TWILIO_MESSAGING_SERVICE_SID) {
    formData.append("MessagingServiceSid", TWILIO_MESSAGING_SERVICE_SID);
  } else {
    formData.append("From", TWILIO_FROM_NUMBER);
  }
  formData.append("Body", body);

  try {
    const response = await fetch(url, {
      method: "POST",
      headers: {
        Authorization: `Basic ${auth}`,
        "Content-Type": "application/x-www-form-urlencoded",
      },
      body: formData.toString(),
    });

    const result = await response.json();

    if (response.ok) {
      return { success: true, sid: result.sid };
    }

    return {
      success: false,
      error: result.message || `HTTP ${response.status}`,
      final: FINAL_TWILIO_CODES.has(result.code),
      code: result.code,
    };
  } catch (error) {
    return {
      success: false,
      error: error instanceof Error ? error.message : "Unknown error",
    };
  }
}

/**
 * Normalize and validate phone number to E.164 format.
 * Accepts: +[1-9][0-9]{1,14} (international E.164)
 * Also handles US numbers without country code (10 or 11 digits).
 * Maximum 20 characters to prevent abuse.
 */
export function normalizePhone(phone: string): string | null {
  if (phone.length > 20) return null;

  // Strip all non-digit characters except leading +
  const cleaned = phone.replace(/[^\d+]/g, "");

  // If no country code, try US normalization
  if (!cleaned.startsWith("+")) {
    const digits = cleaned.replace(/\D/g, "");
    if (digits.length === 10 && digits[0] >= "2") {
      return `+1${digits}`;
    }
    if (digits.length === 11 && digits.startsWith("1") && digits[1] >= "2") {
      return `+${digits}`;
    }
    // Try as-is with + prefix for other formats
    if (digits.length >= 7 && digits.length <= 15) {
      return `+${digits}`;
    }
    return null;
  }

  // Validate E.164 format: +[1-9][0-9]{1,14}
  if (/^\+[1-9]\d{1,14}$/.test(cleaned)) {
    return cleaned;
  }

  return null;
}

export function buildEscalationSMS(
  receiverName: string,
  type: "owner_alert" | "viewer_alert"
): string {
  if (type === "owner_alert") {
    return `Daily OK Alert: ${receiverName} has missed their daily check-in. They've been reminded twice with no response. Open the Daily OK app for details. Reply STOP to opt out.`;
  }
  return `Daily OK Family Alert: ${receiverName} has missed their daily check-in today. Please check on them. Reply STOP to opt out.`;
}
