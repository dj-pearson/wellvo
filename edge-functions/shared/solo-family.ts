/**
 * Solo families (TOP-016, migration 00065): the owner is the one who checks in.
 *
 * Every function here is called only when owner and receiver are the same person,
 * or might be, so ordinary families cost no extra query.
 */

import { supabaseAdmin } from "./supabase.ts";
import { logError, logWarn } from "./logger.ts";
import { sendNotificationToUser } from "./send-notification.ts";
import { nobodyAlertedText } from "./solo-copy.ts";

/** "unknown" when the database could not be asked. */
export type SoloAnswer = "yes" | "no" | "unknown";

function samePerson(a: string | null | undefined, b: string | null | undefined): boolean {
  return !!a && !!b && a.toLowerCase() === b.toLowerCase();
}

/** Whether this person owns the family and checks in to it themselves. */
export async function checksInForSelf(userId: string, familyId: string): Promise<SoloAnswer> {
  const { data, error } = await supabaseAdmin
    .from("families")
    .select("owner_id, mode")
    .eq("id", familyId)
    .maybeSingle();
  if (error) {
    // No such column: 00065 has not run, so nobody is solo yet.
    if (error.code === "42703" || error.code === "PGRST204") return "no";
    logWarn("Could not read the family mode", { error: error.message, userId });
    return "unknown";
  }
  return data?.mode === "solo" && samePerson(data.owner_id, userId) ? "yes" : "no";
}

/** May this member check in? Receivers always, an owner only in a solo family. */
export async function mayCheckIn(
  role: string | undefined,
  userId: string,
  familyId: string,
): Promise<{ allowed: SoloAnswer; solo: boolean }> {
  if (role === "receiver") return { allowed: "yes", solo: false };
  if (role !== "owner") return { allowed: "no", solo: false };
  const allowed = await checksInForSelf(userId, familyId);
  return { allowed, solo: allowed === "yes" };
}

/**
 * Whether an escalation should skip the owner. If the mode cannot be read it
 * does: the owner is the one who missed the check-in, so telling them tells no one.
 */
export async function escalatesToFriends(
  ownerId: string | undefined,
  receiverId: string,
  familyId: string,
): Promise<boolean> {
  return samePerson(ownerId, receiverId) && await checksInForSelf(receiverId, familyId) !== "no";
}

/** Active viewers, or null when they could not be counted. */
export async function countFriends(familyId: string): Promise<number | null> {
  const { count, error } = await supabaseAdmin
    .from("family_members")
    .select("id", { count: "exact", head: true })
    .eq("family_id", familyId)
    .eq("role", "viewer")
    .eq("status", "active");
  return error ? null : count;
}

/** Best effort: whoever missed the check-in may not see it either. */
export async function tellNobodyWasAlerted(userId: string, friends: number, path: string): Promise<void> {
  const { title, body } = nobodyAlertedText(friends);
  try {
    const { sent } = await sendNotificationToUser(
      userId,
      {
        aps: { alert: { title, body }, sound: "default", "interruption-level": "time-sensitive" },
        type: "nobody_alerted",
      },
      { title, body, data: { type: "nobody_alerted" } },
      { priority: 10 },
    );
    if (sent === 0) logWarn("Could not say that nobody was alerted", { path, userId });
  } catch (error) {
    logError("Could not say that nobody was alerted", error, { path, userId });
  }
}
