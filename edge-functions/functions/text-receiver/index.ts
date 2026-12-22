/**
 * What an owner can do about someone who checks in by text (TOP-015). Owner only.
 *
 *   create   { family_id, name, phone, checkin_time?, timezone? }  sends the consent text
 *   list     { family_id }
 *   cancel   { family_id, consent_id }   withdraws a request that has no answer yet
 *   use_app  { family_id, consent_id }   they have the app now
 *
 * pg_cron (service role) sends { action: "retry_stop_notices" }: tell the owners who
 * could not be told about a STOP.
 *
 * Someone who has agreed is an ordinary member: they are removed like any other.
 */

import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { logError, logWarn } from "../../shared/logger.ts";
import { isValidTime24H, isValidTimezone, isValidUUID, sanitizeDisplayName } from "../../shared/validation.ts";
import { normalizePhone, sendSMS } from "../../shared/sms.ts";
import { buildConsentText } from "../../shared/sms-copy.ts";
import { moveToApp } from "../../shared/text-checkins.ts";
import { tellOwner } from "../../shared/text-owner-notice.ts";
import type { OwnerNotice } from "../../shared/text-owner-notice.ts";

const PATH = "/text-receiver";

const REFUSALS: Record<string, [status: number, error: string]> = {
  forbidden: [403, "Only the family owner can do this"],
  solo_family: [403, "This family is set up for your own check-ins, so nobody else can check in to it"],
  subscription_inactive: [403, "Check-ins are off because the subscription has ended"],
  limit_reached: [403, "Receiver limit reached for your subscription tier"],
  already_member: [409, "This number already belongs to someone in the family"],
  opted_out: [409, "This number replied STOP. They have to text START to our number before we can text them"],
  declined: [409, "They said no. You can ask again after 30 days"],
  too_soon: [429, "We have asked recently. Please give them time to answer"],
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}
const bad = (error: string) => json({ error }, 400);

export async function handleTextReceiver(req: Request, auth: AuthResult): Promise<Response> {
  if (!auth.userId && !auth.isServiceRole) return json({ error: "Authentication required" }, 401);
  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return bad("Invalid JSON");
  }
  if (auth.isServiceRole && body?.action === "retry_stop_notices") return await retryStopNotices();
  if (!auth.userId) return json({ error: "Authentication required" }, 401);
  const familyId = body?.family_id;
  if (typeof familyId !== "string" || !isValidUUID(familyId)) return bad("Invalid family_id format");

  const { data: family, error } = await supabaseAdmin.from("families").select("owner_id").eq("id", familyId).maybeSingle();
  if (error) return json({ error: "Please try again" }, 503);
  if (!family || family.owner_id !== auth.userId) return refuse("forbidden");

  switch (body.action ?? "create") {
    case "create":
      return await create(body, familyId, auth.userId);
    case "list":
      return await list(familyId);
    case "cancel":
    case "use_app": {
      const consentId = body.consent_id;
      if (typeof consentId !== "string" || !isValidUUID(consentId)) return bad("Invalid consent_id format");
      return body.action === "cancel" ? await cancel(familyId, consentId) : await useApp(familyId, consentId);
    }
    default:
      return bad("Unknown action");
  }
}

async function retryStopNotices(): Promise<Response> {
  const { data, error } = await supabaseAdmin.rpc("untold_text_consents", { p_phone: null, p_status: "stopped" });
  if (error) {
    logError("Could not read the untold STOPs", error.message, { path: PATH });
    return json({ error: "Please try again" }, 503);
  }
  const notices = (data ?? []) as OwnerNotice[];
  await Promise.all(notices.map((n) => tellOwner("stopped", n)));
  return json({ success: true, notices: notices.length });
}

function refuse(reason: string): Response {
  const [status, error] = REFUSALS[reason] ?? [500, "Please try again"];
  return json({ error, reason }, status);
}

async function create(body: Record<string, unknown>, familyId: string, ownerId: string): Promise<Response> {
  const name = typeof body.name === "string" ? sanitizeDisplayName(body.name) : "";
  if (!name) return bad("Name must be between 1 and 100 characters");
  const phone = typeof body.phone === "string" ? normalizePhone(body.phone) : null;
  if (!phone || !/^\+[1-9]\d{6,14}$/.test(phone)) return bad("Invalid phone number");
  const time = body.checkin_time ?? "08:00";
  if (typeof time !== "string" || !isValidTime24H(time)) return bad("Invalid checkin_time format. Use HH:MM (24-hour)");
  const timezone = body.timezone ?? null;
  if (timezone !== null && (typeof timezone !== "string" || !isValidTimezone(timezone))) {
    return bad("Invalid timezone. Must be a valid IANA timezone");
  }

  const { data, error } = await supabaseAdmin.rpc("request_text_receiver", {
    p_family_id: familyId,
    p_owner_id: ownerId,
    p_phone: phone,
    p_name: name,
    p_checkin_time: time,
    p_timezone: timezone,
  });
  if (error) {
    logError("request_text_receiver failed", error.message, { path: PATH, userId: ownerId });
    return json({ error: "Please try again" }, 503);
  }
  if (data.status !== "pending") return refuse(data.status);

  const text = buildConsentText(data.owner_name, data.checkin_time);
  const sent = await sendSMS(phone, text);
  // A number that can never be texted gives its seat back. Otherwise the owner may
  // try again at once.
  const { error: recordError } = await supabaseAdmin
    .from("sms_consents")
    .update(
      sent.success ? { consent_text: text } : { consent_sent_at: null, ...(sent.final ? { status: "ended" } : {}) },
    )
    .eq("id", data.consent_id)
    .eq("status", "pending");
  if (recordError) logWarn("Could not record a consent text", { path: PATH, error: recordError.message });
  if (!sent.success) {
    logWarn("Could not send a consent text", { path: PATH, error: sent.error });
    return json({
      error: sent.final ? "This number can't be texted" : "The text could not be sent. Please try again",
      reason: "text_failed",
    }, sent.final ? 422 : 503);
  }
  return json({ success: true, consent_id: data.consent_id, status: "pending" });
}

async function list(familyId: string): Promise<Response> {
  const { data, error } = await supabaseAdmin
    .from("sms_consents")
    .select("id, user_id, name, phone, status, checkin_time, consent_sent_at, consented_at, stopped_at, expires_at")
    .eq("family_id", familyId)
    .neq("status", "ended")
    .order("created_at", { ascending: true });
  if (error) return json({ error: "Please try again" }, 503);
  return json({ success: true, text_receivers: data ?? [] });
}

async function cancel(familyId: string, consentId: string): Promise<Response> {
  const { data, error } = await supabaseAdmin
    .from("sms_consents")
    .update({ status: "ended", updated_at: new Date().toISOString() })
    .eq("id", consentId)
    .eq("family_id", familyId)
    .eq("status", "pending")
    .select("id");
  if (error) return json({ error: "Please try again" }, 503);
  return data?.length ? json({ success: true }) : json({ error: "There is no open request to withdraw" }, 404);
}

async function useApp(familyId: string, consentId: string): Promise<Response> {
  const { data, error } = await supabaseAdmin
    .from("sms_consents")
    .select("user_id")
    .eq("id", consentId)
    .eq("family_id", familyId)
    .maybeSingle();
  if (error) return json({ error: "Please try again" }, 503);
  if (!data?.user_id || !(await moveToApp(familyId, data.user_id))) {
    return json({ error: "They don't check in by text" }, 404);
  }
  return json({ success: true });
}
