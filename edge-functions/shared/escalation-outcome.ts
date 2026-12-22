/**
 * What a prompt or an escalation step should do next, given what happened to it
 * (TOP-006). Pure.
 *
 * Every failed send has exactly one thing that retries it:
 *   * An escalation step answers 503 and the dispatch outbox (migration 00056)
 *     resends it. Its log rows never set next_retry_at.
 *   * A check-in prompt answers 2xx or 404, both final for the outbox, and
 *     retry_undelivered_notifications (migration 00057) resends it from
 *     next_retry_at. It answers 503 only when no log row could be written.
 */

import { buildAlertLogRow, EMAIL_ONLY, LOG_TYPE } from "./alert-fanout.ts";
import type { AlertRecipient, ChannelFailure } from "./alert-fanout.ts";

/** A notification_log row an earlier attempt or step left for this request. */
export interface PriorRow {
  id: string;
  user_id: string;
  type: string;
  status: string;
  error_message?: string | null;
}

export interface ResendPlan {
  /** Not told yet, or told by email alone. */
  toSend: AlertRecipient[];
  alreadyReached: number;
  /** user id -> the row to update. */
  existingRowIds: Map<string, string>;
  /** Those in toSend who have the email already. */
  alreadyEmailed: Set<string>;
}

/** "delivered" is not one: that comes from the phone. */
function byEmailOnly(row: PriorRow): boolean {
  return row.status === "sent" && (row.error_message ?? "").startsWith(EMAIL_ONLY);
}

/** On a resend, leave alone whoever an earlier attempt of this step reached. */
export function planResend(recipients: AlertRecipient[], prior: PriorRow[]): ResendPlan {
  const plan: ResendPlan = { toSend: [], alreadyReached: 0, existingRowIds: new Map(), alreadyEmailed: new Set() };
  for (const r of recipients) {
    const rows = prior.filter((p) => p.user_id === r.userId && p.type === LOG_TYPE[r.role]);
    if (rows.some((p) => p.status !== "failed" && !byEmailOnly(p))) {
      plan.alreadyReached++;
      continue;
    }
    plan.toSend.push(r);
    const emailed = rows.find(byEmailOnly);
    if (emailed) plan.alreadyEmailed.add(r.userId);
    if (rows.length > 0) plan.existingRowIds.set(r.userId, (emailed ?? rows[0]).id);
  }
  return plan;
}

export function ownerWasReached(prior: PriorRow[]): boolean {
  return prior.some((p) => p.type === LOG_TYPE.owner && p.status !== "failed");
}

export interface StepResult {
  role: AlertRecipient["role"];
  recipients: number;
  /** By this attempt or an earlier one. */
  reached: number;
  /**
   * How many of `reached` have it by email alone. They are told, but nothing
   * moves slower for it than if they had no email (TOP-012): their phone is
   * tried again, and the viewers do not wait for the owner to open an inbox.
   */
  emailedOnly?: number;
  /** Someone not reached on their phone might be next time. */
  unreachedRetryable: boolean;
  /** Whether SMS was allowed could not be read. */
  settingsFailed: boolean;
  /** From the step 2 log row. Only step 3 reads it. */
  ownerReached: boolean;
}

export interface StepDecision {
  /** Answer 503, so the outbox resends the step. */
  resend: boolean;
  /** Do not wait out the reminder interval before telling the viewers. */
  bringForwardViewers: boolean;
  /** Owner and viewers have all been tried and nobody knows. */
  nobodyReached: boolean;
}

export function decideStep(s: StepResult): StepDecision {
  const onPhone = s.reached - (s.emailedOnly ?? 0);
  const someoneUnreached = onPhone < s.recipients;
  return {
    resend: someoneUnreached && (s.unreachedRetryable || s.settingsFailed),
    bringForwardViewers: s.role === "owner" && onPhone === 0,
    nobodyReached: s.role === "viewer" && s.reached === 0 && !s.ownerReached,
  };
}

/** Retry waits after the first are set by retry_undelivered_notifications. */
export const FIRST_RETRY_MS = 2 * 60 * 1000;

/**
 * The log row for one check-in prompt. next_retry_at is set after a success too,
 * because the device has not confirmed it yet. One row however many devices: a
 * retry goes to all of them, so a row each would multiply the retries.
 */
export function buildPromptLogRow(
  receiverId: string,
  /** Null when no request is pending. Nothing to retry then. */
  requestId: string | null,
  failure: ChannelFailure | null,
  now: number,
) {
  return {
    ...buildAlertLogRow({ userId: receiverId, role: "receiver" }, [failure], requestId),
    type: "checkin_reminder" as const,
    next_retry_at: requestId ? new Date(now + FIRST_RETRY_MS).toISOString() : null,
    max_retries: 3,
  };
}
