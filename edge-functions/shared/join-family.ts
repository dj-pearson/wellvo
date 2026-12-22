import { supabaseAdmin } from "./supabase.ts";
import { logError } from "./logger.ts";
import { moveToApp } from "./text-checkins.ts";

/**
 * The outcome of redeeming an invite, from the `redeem_invite` RPC (00054).
 *
 * All three join paths — invite link (invite-receiver accept), phone match
 * (auto-join) and pairing code (redeem-code) — go through this one function so
 * the join is a single transaction: the invite cannot be redeemed twice, the
 * plan's receiver limit is enforced at the moment of joining, and an owner
 * who joins another family keeps their owner role.
 */
export type JoinResult =
  | {
    status: "joined";
    family_id: string;
    member_id: string;
    role: string;
    checkin_time: string | null;
    name: string | null;
    owner_name: string | null;
  }
  | { status: "already_member"; family_id: string; role: string; owner_name: string | null }
  | { status: "limit_reached"; family_id: string }
  | { status: "invalid" }
  | { status: "error" };

export async function redeemInvite(
  inviteId: string,
  userId: string,
  timezone?: string | null,
): Promise<JoinResult> {
  const { data, error } = await supabaseAdmin.rpc("redeem_invite", {
    p_invite_id: inviteId,
    p_user_id: userId,
    p_timezone: timezone ?? null,
  });
  if (error && isMissingFunction(error)) {
    // The edge deploy is not gated on the migration run, so this can be live
    // before 00054 creates redeem_invite. Joining must keep working in that
    // window, so fall back to the pre-00054 step-by-step join.
    return await legacyRedeemInvite(inviteId, userId, timezone);
  }
  if (error || !data) {
    logError("redeem_invite failed", error, { userId });
    return { status: "error" };
  }
  const result = data as JoinResult;
  // Someone who checked in by text has the app now (TOP-015).
  if (result.status === "already_member") await moveToApp(result.family_id, userId);
  return result;
}

/** PostgREST "function not found" (PGRST202) or Postgres 42883. */
function isMissingFunction(error: { code?: string }): boolean {
  return error.code === "PGRST202" || error.code === "42883";
}

/**
 * The join as it worked before 00054, kept only for the deploy window above.
 * Not atomic and does not re-check the plan limit; remove once 00054 is live.
 */
async function legacyRedeemInvite(
  inviteId: string,
  userId: string,
  timezone?: string | null,
): Promise<JoinResult> {
  const { data: invite } = await supabaseAdmin
    .from("invite_tokens")
    .select("*")
    .eq("id", inviteId)
    .is("used_by", null)
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();
  if (!invite) return { status: "invalid" };

  const { data: existing } = await supabaseAdmin
    .from("family_members")
    .select("id, status, role")
    .eq("family_id", invite.family_id)
    .eq("user_id", userId)
    .maybeSingle();
  if (existing?.status === "active") {
    return { status: "already_member", family_id: invite.family_id, role: existing.role, owner_name: null };
  }

  const { data: member, error: memberError } = await supabaseAdmin
    .from("family_members")
    .upsert({
      family_id: invite.family_id,
      user_id: userId,
      role: invite.role,
      status: "active",
      joined_at: new Date().toISOString(),
    }, { onConflict: "family_id,user_id" })
    .select()
    .single();
  if (memberError || !member) {
    logError("legacy join: member upsert failed", memberError, { userId });
    return { status: "error" };
  }

  if (invite.role === "receiver") {
    await supabaseAdmin.from("receiver_settings").upsert({
      family_member_id: member.id,
      checkin_time: invite.checkin_time || "08:00",
      timezone: timezone || "America/New_York",
    }, { onConflict: "family_member_id" });
  }

  const updates: Record<string, string> = { role: invite.role };
  if (invite.name) updates.display_name = invite.name;
  await supabaseAdmin.from("users").update(updates).eq("id", userId);
  await supabaseAdmin.from("invite_tokens").update({ used_by: userId }).eq("id", invite.id);

  return {
    status: "joined",
    family_id: invite.family_id,
    member_id: member.id,
    role: invite.role,
    checkin_time: invite.checkin_time,
    name: invite.name,
    owner_name: null,
  };
}

/** Shown to the person joining; `role` is the invite's. */
export function limitReachedMessage(role: string): string {
  return role === "viewer"
    ? "This family already has as many people getting alerts as its plan allows. Ask the person who invited you to upgrade their plan or remove someone first."
    : "This family has no free receiver slots. Ask the person who invited you to upgrade their plan or remove someone first.";
}

/**
 * Why this app may not redeem this invite, or null when it may. Check before
 * redeemInvite, so that a refused invite stays open.
 *
 * iOS builds from before TOP-024 open the check-in screen for everyone who joins,
 * whatever role the answer names. A friend who should get alerts would be told to
 * check in every day, until they next start the app. So an app says
 * `accepts_viewer: true` (or "true": the iOS client sends strings) once it opens the
 * right screen. Older ones show `error` as it is, in the link and in the code screen,
 * and can use the same invite after an update. Send it with a 403: they take a 409 as
 * joined, and count a 400 as a mistyped code.
 */
export function joinRefusal(
  role: string,
  client: { accepts_viewer?: unknown },
): { error: string; reason: string } | null {
  if (role !== "viewer" || String(client.accepts_viewer) === "true") return null;
  return {
    error: "This invite is for getting alerts, and your version of Daily OK can't open it yet. Update the app, then use the same invite again.",
    reason: "update_required",
  };
}

const CHECK_FAILED = {
  error: "We couldn't open this invite right now. Please try again in a moment.",
  reason: "unavailable",
};

/**
 * Why this person may not accept an invite to check in, or null when they may. A
 * person has one check-in a day, for one family: the apps show one, and the scheduler
 * would ask twice. Check before redeemInvite, so that the invite stays open.
 *
 * The invite's own family doesn't count: redeem_invite answers "already a member".
 */
export async function checkInRefusal(
  invite: { role: string; family_id: string },
  userId: string,
): Promise<{ error: string; reason: string } | null> {
  if (invite.role !== "receiver") return null;

  const [receiving, solo] = await Promise.all([
    supabaseAdmin
      .from("family_members")
      .select("family_id")
      .eq("user_id", userId)
      .eq("role", "receiver")
      .eq("status", "active")
      .neq("family_id", invite.family_id)
      .limit(1),
    supabaseAdmin
      .from("families")
      .select("id")
      .eq("owner_id", userId)
      .eq("mode", "solo")
      .neq("id", invite.family_id)
      .limit(1),
  ]);
  // No such column: 00065 has not run, so nobody is solo yet.
  const soloError = solo.error && !["42703", "PGRST204"].includes(solo.error.code) ? solo.error : null;
  if (receiving.error || soloError) {
    logError("Could not tell whether this person checks in elsewhere", receiving.error ?? soloError, { userId });
    return CHECK_FAILED;
  }
  if (receiving.data?.length) {
    return {
      error: "You already check in with another family on Daily OK, so you can't use this invite. Ask that family to remove you first, or to invite the person who sent it to get alerts about you.",
      reason: "already_checks_in",
    };
  }
  if (solo.data?.length) {
    return {
      error: "You already check in for yourself on Daily OK, so you can't use this invite. You can invite the person who sent it to get your alerts.",
      reason: "already_checks_in",
    };
  }
  return null;
}
