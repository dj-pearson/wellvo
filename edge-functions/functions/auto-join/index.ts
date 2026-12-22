import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { isValidTimezone } from "../../shared/validation.ts";
import { checkInRefusal, joinRefusal, limitReachedMessage, redeemInvite } from "../../shared/join-family.ts";

/**
 * Auto-join: matches an authenticated user's phone number to a pending invite.
 *
 * When a receiver signs in, the app calls this endpoint. We take the phone
 * number Supabase Auth verified by SMS code, find a matching unused
 * invite_token, and join the family through redeem_invite — no link or code
 * needed. Accounts without a verified phone (Apple / email sign-in) get
 * `no_phone` and join with the invite link or pairing code instead.
 */
export async function handleAutoJoin(
  req: Request,
  auth: AuthResult,
): Promise<Response> {
  if (!auth.userId) {
    return new Response(
      JSON.stringify({ error: "Authentication required" }),
      { status: 401, headers: { "Content-Type": "application/json" } },
    );
  }

  // Optional fields; shipped builds send no body, or the timezone alone.
  let timezone: string | null = null;
  let client: { accepts_viewer?: unknown } = {};
  try {
    const body = await req.json();
    client = body ?? {};
    if (typeof body?.timezone === "string" && isValidTimezone(body.timezone)) {
      timezone = body.timezone;
    }
  } catch {
    // No or non-JSON body — fine.
  }

  // Get the user's phone from Supabase Auth
  const { data: authUser, error: authError } =
    await supabaseAdmin.auth.admin.getUserById(auth.userId);

  if (authError || !authUser?.user) {
    return new Response(
      JSON.stringify({ error: "Could not retrieve user info" }),
      { status: 500, headers: { "Content-Type": "application/json" } },
    );
  }

  // Only a number Supabase Auth has verified by SMS code may claim an invite.
  // The users.phone column is NOT a fallback: it was client-writable, so
  // trusting it let anyone type a victim's number and take their invite.
  const userPhone = authUser.user.phone_confirmed_at ? authUser.user.phone : null;
  if (!userPhone) {
    return new Response(
      JSON.stringify({ matched: false, reason: "no_phone" }),
      { headers: { "Content-Type": "application/json" } },
    );
  }

  return tryMatchPhone(userPhone, auth.userId, timezone, client);
}

async function tryMatchPhone(
  phone: string,
  userId: string,
  timezone: string | null,
  client: { accepts_viewer?: unknown },
): Promise<Response> {
  // Normalize to digits-only for comparison
  const normalized = phone.replace(/[^\d]/g, "");
  // Try both with and without leading 1
  const variants = [normalized];
  if (normalized.startsWith("1") && normalized.length === 11) {
    variants.push(normalized.slice(1));
  } else if (normalized.length === 10) {
    variants.push("1" + normalized);
  }

  // Find a matching unused, non-expired invite
  // invite_tokens.phone is stored in various formats, so we normalize in the query
  const { data: invites, error: inviteError } = await supabaseAdmin
    .from("invite_tokens")
    .select("*")
    .is("used_by", null)
    .gt("expires_at", new Date().toISOString())
    .order("created_at", { ascending: false });

  if (inviteError || !invites || invites.length === 0) {
    return new Response(
      JSON.stringify({ matched: false, reason: "no_pending_invites" }),
      { headers: { "Content-Type": "application/json" } },
    );
  }

  // Match by normalized phone
  const matching = invites.filter((inv: { phone: string | null }) => {
    const invPhone = (inv.phone ?? "").replace(/[^\d]/g, "");
    if (!invPhone) return false;
    return variants.some(
      (v) => v === invPhone || v === invPhone.replace(/^1/, ""),
    );
  });

  // One this app cannot take stays open for when it can. One to check in goes first:
  // apps look here only while the person has no family, so the other is not found again.
  const toCheckIn = matching.find((inv: { role: string }) => inv.role === "receiver");
  const elsewhere = toCheckIn ? await checkInRefusal(toCheckIn, userId) : null;
  if (elsewhere?.reason === "unavailable") return json(elsewhere, 503);
  const invite = (elsewhere ? null : toCheckIn) ??
    matching.find((inv: { role: string }) => inv.role !== "receiver" && !joinRefusal(inv.role, client));

  if (!invite && elsewhere) {
    return json({ matched: false, reason: elsewhere.reason, message: elsewhere.error });
  }

  if (!invite && matching.length > 0) {
    const { error, reason } = joinRefusal(matching[0].role, client)!;
    return json({ matched: false, reason, message: error });
  }

  if (!invite) {
    return new Response(
      JSON.stringify({ matched: false, reason: "no_matching_invite" }),
      { headers: { "Content-Type": "application/json" } },
    );
  }

  const result = await redeemInvite(invite.id, userId, timezone);

  switch (result.status) {
    case "joined":
      return json({
        matched: true,
        family_id: result.family_id,
        role: result.role,
        checkin_time: result.checkin_time,
        owner_name: result.owner_name,
      });
    case "already_member":
      return json({
        matched: true,
        already_member: true,
        family_id: result.family_id,
        role: result.role,
      });
    case "limit_reached":
      return json({ matched: false, reason: "limit_reached", message: limitReachedMessage(invite.role) });
    case "invalid":
      // Redeemed or expired between the lookup and the join.
      return json({ matched: false, reason: "no_matching_invite" });
    default:
      return json({ error: "Failed to join family" }, 500);
  }
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
