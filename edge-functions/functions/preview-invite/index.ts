import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { logError } from "../../shared/logger.ts";
import { checkInRefusal, joinRefusal } from "../../shared/join-family.ts";
import { attemptsRemaining, clientIp, lockedOut, recordAttempt } from "../../shared/pairing-code-lockout.ts";

interface Invite {
  id: string;
  role: string;
  family_id: string;
  checkin_time: string | null;
  used_by: string | null;
  expires_at: string;
}

interface Refusal {
  error: string;
  reason: string;
}

const COLUMNS = "id, role, family_id, checkin_time, used_by, expires_at";

/**
 * What an invite is for, so that the app can ask before it accepts (TOP-027). Changes
 * nothing. It has its own route so that an app talking to an older server gets a 404,
 * never a join nobody agreed to.
 *
 * Body: `token` or `code`, and `accepts_viewer`. Answers
 * `{ role, owner_name, checkin_time, refusal? }`; with a `refusal` the invite can't be
 * accepted, and its `error` is what to show. Joining checks everything again.
 */
export async function handlePreviewInvite(req: Request, auth: AuthResult): Promise<Response> {
  if (!auth.userId) return json({ error: "Authentication required" }, 401);
  const userId = auth.userId;

  let body: { token?: unknown; code?: unknown; accepts_viewer?: unknown };
  try {
    body = await req.json() ?? {};
  } catch {
    return json({ error: "Invalid request" }, 400);
  }

  const found = typeof body.code === "string"
    ? await byCode(body.code.trim(), userId, clientIp(req))
    : await byToken(body.token, userId);
  if (found instanceof Response) return found;
  const { invite, member } = found;

  const { data: family } = await supabaseAdmin
    .from("families").select("owner_id").eq("id", invite.family_id).maybeSingle();
  const { data: owner } = family
    ? await supabaseAdmin.from("users").select("display_name").eq("id", family.owner_id).maybeSingle()
    : { data: null };

  const refusal = member
    ? { error: "You're already part of this family.", reason: "already_member" }
    : joinRefusal(invite.role, body) ?? await checkInRefusal(invite, userId) ?? await ownerRefusal(invite, userId);
  if (refusal?.reason === "unavailable") return json(refusal, 503);

  return json({
    role: invite.role,
    owner_name: owner?.display_name ?? null,
    checkin_time: invite.role === "receiver" ? invite.checkin_time : null,
    ...(refusal ? { refusal } : {}),
  });
}

type Found = { invite: Invite; member: boolean } | Response;

async function byCode(code: string, userId: string, ip: string | null): Promise<Found> {
  const locked = await lockedOut(userId, ip);
  if (locked) return locked;
  if (!/^\d{6}$/.test(code)) return json({ error: "Please enter a valid 6-digit code" }, 400);

  const { data: invite, error } = await supabaseAdmin
    .from("invite_tokens")
    .select(COLUMNS)
    .eq("pairing_code", code)
    .is("used_by", null)
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();
  if (error) return unavailable(error, userId);
  if (!invite) {
    const failures = await recordAttempt(userId, ip, false);
    return json({
      error: "Invalid or expired code. Please check and try again.",
      attemptsRemaining: attemptsRemaining(failures),
    }, 400);
  }
  await recordAttempt(userId, ip, true);
  const member = await isMember(invite.family_id, userId);
  return member === null ? unavailable(null, userId) : { invite, member };
}

/**
 * Also finds an invite that was used or has expired, when it is for a family this
 * person is in: people keep the text message and tap its link to open the app.
 */
async function byToken(token: unknown, userId: string): Promise<Found> {
  if (typeof token !== "string" || token.length > 500 || !/^[0-9a-f]+$/i.test(token)) {
    return json({ error: "Invalid invite token format" }, 400);
  }
  const { data: invite, error } = await supabaseAdmin
    .from("invite_tokens")
    .select(COLUMNS)
    .eq("token", token)
    .maybeSingle();
  if (error) return unavailable(error, userId);
  const member = invite ? await isMember(invite.family_id, userId) : false;
  if (member === null) return unavailable(null, userId);
  const open = invite && !invite.used_by && Date.parse(invite.expires_at) > Date.now();
  if (!invite || (!open && !member)) {
    return json({ error: "This invite link is invalid or has expired" }, 400);
  }
  return { invite, member };
}

/** null when the database could not be asked. Some owners have no membership row (00021). */
async function isMember(familyId: string, userId: string): Promise<boolean | null> {
  const [membership, owned] = await Promise.all([
    supabaseAdmin.from("family_members").select("id")
      .eq("family_id", familyId).eq("user_id", userId).eq("status", "active").limit(1),
    supabaseAdmin.from("families").select("id").eq("id", familyId).eq("owner_id", userId).limit(1),
  ]);
  if (membership.error || owned.error) return null;
  return !!membership.data?.length || !!owned.data?.length;
}

/**
 * Someone who runs a family keeps that as their home, and the apps have no check-in
 * button there. Accepting would only produce alerts about check-ins they can't make.
 */
async function ownerRefusal(invite: Invite, userId: string): Promise<Refusal | null> {
  if (invite.role !== "receiver") return null;
  const { data, error } = await supabaseAdmin.from("families").select("id").eq("owner_id", userId).limit(1);
  if (error) return { error: UNAVAILABLE, reason: "unavailable" };
  return data?.length
    ? {
      error: "You manage your own family on Daily OK, so this account can't check in with another one. Sign in with a different account to use this invite.",
      reason: "owns_family",
    }
    : null;
}

const UNAVAILABLE = "We couldn't open this invite right now. Please try again in a moment.";

function unavailable(error: unknown, userId: string): Response {
  logError("Could not look up an invite", error, { userId, path: "/preview-invite" });
  return json({ error: UNAVAILABLE, reason: "unavailable" }, 503);
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
