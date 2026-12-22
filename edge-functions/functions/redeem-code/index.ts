import { supabaseAdmin } from "../../shared/supabase.ts";
import type { AuthResult } from "../../shared/auth.ts";
import { isValidTimezone } from "../../shared/validation.ts";
import { checkInRefusal, joinRefusal, limitReachedMessage, redeemInvite } from "../../shared/join-family.ts";
import { attemptsRemaining, clientIp, lockedOut, recordAttempt } from "../../shared/pairing-code-lockout.ts";

interface RedeemRequest {
  code: string;
  timezone?: string;
  accepts_viewer?: unknown;
}

/**
 * Redeem a 6-digit pairing code to join a family.
 *
 * This enables the "iPad setup" flow: a receiver gets an SMS on their phone,
 * then opens the app on their iPad, signs in (Apple / email), and enters the
 * pairing code to bind their account to the family.
 *
 * Brute-force protection is durable (pairing_code_attempts, 00054): per-user
 * and per-IP limits survive restarts, and the IP limit also covers a second
 * account. It used to be only an in-memory map keyed per user, reset by every
 * deploy; that map remains as the fallback when the table is unavailable.
 */
export async function handleRedeemCode(
  req: Request,
  auth: AuthResult,
): Promise<Response> {
  if (!auth.userId) {
    return json({ error: "Authentication required" }, 401);
  }
  const userId = auth.userId;
  const ip = clientIp(req);

  const locked = await lockedOut(userId, ip);
  if (locked) return locked;

  const body: RedeemRequest = await req.json();
  const code = (body.code || "").trim();

  if (!/^\d{6}$/.test(code)) {
    return json({ error: "Please enter a valid 6-digit code" }, 400);
  }

  // Validate timezone if provided
  if (body.timezone && !isValidTimezone(body.timezone)) {
    return json({ error: "Invalid timezone. Must be a valid IANA timezone" }, 400);
  }

  // Look up a matching, unused, non-expired invite by pairing code
  const { data: invite, error: inviteError } = await supabaseAdmin
    .from("invite_tokens")
    .select("id, role, family_id")
    .eq("pairing_code", code)
    .is("used_by", null)
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();

  if (inviteError || !invite) {
    const failures = await recordAttempt(userId, ip, false);
    return json({
      error: "Invalid or expired code. Please check and try again.",
      attemptsRemaining: attemptsRemaining(failures),
    }, 400);
  }

  await recordAttempt(userId, ip, true);

  const refusal = joinRefusal(invite.role, body);
  if (refusal) return json(refusal, 403);
  const elsewhere = await checkInRefusal(invite, userId);
  if (elsewhere) return json(elsewhere, elsewhere.reason === "unavailable" ? 503 : 403);

  const result = await redeemInvite(invite.id, userId, body.timezone);

  switch (result.status) {
    case "joined":
      return json({
        success: true,
        family_id: result.family_id,
        role: result.role,
        checkin_time: result.checkin_time,
        name: result.name,
        owner_name: result.owner_name,
      });
    case "already_member":
      return json({
        success: true,
        already_member: true,
        family_id: result.family_id,
        role: result.role,
      });
    case "limit_reached":
      return json({ error: limitReachedMessage(invite.role), reason: "limit_reached" }, 403);
    case "invalid":
      // Redeemed or expired between the lookup and the join.
      return json({ error: "Invalid or expired code. Please check and try again." }, 400);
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
