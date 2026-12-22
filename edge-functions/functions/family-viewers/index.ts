/**
 * POST /family-viewers: the people who are alerted when a check-in is missed.
 *
 * Owner only. In a solo family ('For myself') these are the user's friends. For the
 * screens of TOP-017 and TOP-025; needs migration 00066.
 *
 * Every request has `action` and `family_id`.
 *
 *   { "action": "list", "family_id": "<uuid>" }
 *   200 {
 *     "success": true,
 *     "mode": "family" | "solo",
 *     "max_viewers": 1,          // what the plan allows, the free friend included
 *     "full": false,             // viewers + invites >= max_viewers: offer no "add"
 *     "viewers": [{ "user_id": "<uuid>", "name": "Jo", "joined_at": "<ISO time>" | null }],
 *     "invites": [{              // open ones only
 *       "id": "<uuid>", "name": "Jo", "phone": "+15005550110",
 *       "invite_link": "https://...", "pairing_code": "123456", "invite_message": "Hi Jo! ...",
 *       "created_at": "<ISO time>", "expires_at": "<ISO time>"
 *     }]
 *   }
 *
 *   { "action": "invite", "family_id": "<uuid>", "name": "Jo", "phone": "+15005550110" }
 *   200 { "success": true, "invite_id": "<uuid>", "invite_token": "<hex>", "invite_link": "https://...",
 *         "pairing_code": "123456", "invite_message": "Hi Jo! ...", "expires_at": "<ISO time>" }
 *     Nothing is sent: the owner's phone sends invite_message, as for /invite-receiver.
 *     The same number again replaces the earlier invite, also one to check in. For a
 *     re-send without a new code, use the invite_message from "list".
 *   403 { "error": "...", "reason": "limit_reached", "max_viewers": 1, "viewer_count": 1, "pending_count": 0 }
 *
 *   { "action": "revoke_invite", "family_id": "<uuid>", "invite_id": "<uuid>" }
 *   { "action": "remove", "family_id": "<uuid>", "user_id": "<uuid>" }
 *   200 { "success": true }
 *   404 { "error": "...", "reason": "not_found" }     already used, revoked or gone: list again
 *
 *   Any action:
 *   400 { "error": "..." }                              something in the request is wrong
 *   403 { "error": "...", "reason": "not_owner" }
 *   503 { "error": "...", "reason": "unavailable" }     try again later; nothing was changed
 * `error` can be shown as it is.
 *
 * Joining goes through the same paths as for a receiver: the link (/invite-receiver,
 * action "accept"), the code (/redeem-code) and the phone number (/auto-join). Each
 * answers with "role": "viewer" and "checkin_time": null, and the app must open the
 * viewer home. It has to send "accepts_viewer": true, or it is refused with 403 and
 * "reason": "update_required" (auto-join: "matched": false and that reason). See
 * joinRefusal() in shared/join-family.ts. Android has a viewer home in both flavours,
 * so a viewer invite works in the receiver-only release too.
 */

import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { logError } from "../../shared/logger.ts";
import { isValidUUID, sanitizeDisplayName } from "../../shared/validation.ts";
import { generateInviteToken, generatePairingCode, isValidPhone } from "../../shared/invite-credentials.ts";
import { buildInviteLink, buildViewerInviteMessage } from "../../shared/invite-message.ts";

const PATH = "/family-viewers";

interface ViewersRequest {
  action?: unknown;
  family_id?: unknown;
  name?: unknown;
  phone?: unknown;
  invite_id?: unknown;
  user_id?: unknown;
}

interface OpenInvite {
  id: string;
  name: string | null;
  phone: string;
  token: string;
  pairing_code: string;
  created_at: string;
  expires_at: string;
}

const isUUID = (value: unknown): value is string => typeof value === "string" && isValidUUID(value);

export async function handleFamilyViewers(req: Request, auth: AuthResult): Promise<Response> {
  if (!auth.userId) return refuse(401, "Authentication required");

  let body: ViewersRequest;
  try {
    body = await req.json() ?? {};
  } catch {
    return refuse(400, "Invalid request");
  }
  if (!isUUID(body.family_id)) return refuse(400, "A valid family_id is required");
  const family = { p_family_id: body.family_id, p_owner_id: auth.userId };

  switch (body.action) {
    case "list":
      return await list(family);
    case "invite":
      return await invite(family, body);
    case "revoke_invite":
      if (!isUUID(body.invite_id)) return refuse(400, "A valid invite_id is required");
      return answer(await call("revoke_viewer_invite", { ...family, p_invite_id: body.invite_id }));
    case "remove":
      if (!isUUID(body.user_id)) return refuse(400, "A valid user_id is required");
      return answer(await call("remove_family_viewer", { ...family, p_user_id: body.user_id }));
    default:
      return refuse(400, "Unknown action");
  }
}

type Family = { p_family_id: string; p_owner_id: string };

async function list(family: Family): Promise<Response> {
  const result = await call("list_family_viewers", family);
  if (result.status !== "ok") return answer(result);
  const { mode, max_viewers, viewers } = result;
  const invites = (result.invites as OpenInvite[]).map(({ token, ...invite }) => ({
    ...invite,
    ...toSend(invite.name ?? "", token, invite.pairing_code, mode),
  }));
  return Response.json({
    success: true,
    mode,
    max_viewers,
    full: viewers.length + invites.length >= max_viewers,
    viewers,
    invites,
  });
}

async function invite(family: Family, body: ViewersRequest): Promise<Response> {
  const { name, phone } = body;
  if (typeof name !== "string" || name.trim().length === 0 || name.length > 255) {
    return refuse(400, "Name must be between 1 and 255 characters");
  }
  if (typeof phone !== "string" || phone.length > 20 || !isValidPhone(phone)) {
    return refuse(400, "Invalid phone number. Please use E.164 format (e.g., +15551234567) or a valid US number.");
  }

  const token = generateInviteToken();
  let pairingCode = "";
  let result: Result = { status: "code_taken" };
  // The code is unique among open invites, so a rare clash needs another one.
  for (let attempt = 0; attempt < 3 && result.status === "code_taken"; attempt++) {
    pairingCode = generatePairingCode();
    result = await call("create_viewer_invite", {
      ...family,
      p_name: name.trim(),
      p_phone: phone,
      p_token: token,
      p_pairing_code: pairingCode,
    });
  }
  if (result.status !== "created") return answer(result);
  return Response.json({
    success: true,
    invite_id: result.invite_id,
    invite_token: token,
    pairing_code: pairingCode,
    expires_at: result.expires_at,
    ...toSend(name, token, pairingCode, result.mode),
  });
}

function toSend(name: string, token: string, pairingCode: string, mode: string) {
  const link = buildInviteLink(token, pairingCode, "viewer");
  return {
    invite_link: link,
    invite_message: buildViewerInviteMessage(sanitizeDisplayName(name), link, pairingCode, mode === "solo"),
  };
}

// deno-lint-ignore no-explicit-any
type Result = { status: string; [key: string]: any };

async function call(fn: string, args: Record<string, unknown>): Promise<Result> {
  const { data, error } = await supabaseAdmin.rpc(fn, args);
  if (!error && data) return data;
  if (error?.code === "23505") return { status: "code_taken" };
  // Also the case while this build runs ahead of migration 00066.
  logError(`${fn} failed`, error, { path: PATH, userId: args.p_owner_id as string });
  return { status: "failed" };
}

/** Every outcome that needs no more than its status. */
function answer(result: Result): Response {
  const { status, ...details } = result;
  switch (status) {
    case "revoked":
    case "removed":
      return Response.json({ success: true });
    case "not_owner":
      return refuse(403, "Only the family owner can choose who gets alerts", { reason: status });
    case "not_found":
      return refuse(404, "That was already used or removed", { reason: status });
    case "limit_reached":
      return refuse(403, limitText(details.max_viewers), { reason: status, ...details });
    default:
      return refuse(503, "This isn't available right now. Please try again later.", { reason: "unavailable" });
  }
}

function limitText(max: number): string {
  if (max === 0) return "Your plan doesn't include anyone else getting alerts. Upgrade to add someone.";
  const people = max === 1 ? "one person" : `${max} people`;
  return `Your plan allows ${people} to get alerts, counting invites that are still open. Upgrade, or remove someone first.`;
}

function refuse(status: number, error: string, extra: Record<string, unknown> = {}): Response {
  return Response.json({ error, ...extra }, { status });
}
