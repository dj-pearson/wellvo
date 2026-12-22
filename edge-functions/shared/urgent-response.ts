/**
 * Decisions about urgent check-in responses (Need Help, Call Me, kid SOS):
 * what counts as urgent, when a repeat is the same request, and what the family
 * is told (TOP-001).
 *
 * Pure on purpose, for the same reason as checkin-time.ts: the handler builds a
 * Supabase client at module load, so nothing in it can be unit-tested.
 */

export type UrgentAlertType = "need_help" | "call_me";

/** Two identical urgent responses this close together are one request. */
export const URGENT_DEDUP_WINDOW_MS = 2 * 60_000;

/**
 * The alert an incoming response calls for, or null when it is routine. A kid
 * SOS arrives as response_type "ok" with kid_response_type "sos" and is treated
 * as a request for help.
 */
export function urgentAlertType(
  responseType: string | null | undefined,
  kidResponseType: string | null | undefined,
): UrgentAlertType | null {
  if (kidResponseType === "sos") return "need_help";
  if (responseType === "need_help" || responseType === "call_me") return responseType;
  return null;
}

interface CheckinRow {
  response_type?: string | null;
  kid_response_type?: string | null;
}

/**
 * Which of the day's check-ins (newest first) a routine check-in duplicates.
 * Any row counts, as it always has. Since 00055 a day can hold an urgent row
 * beside the routine one; the routine row is preferred so an "I'm OK" retry is
 * not answered with the id of a help request, which Undo would then delete.
 */
export function pickDuplicateOfRoutine<T extends CheckinRow>(rows: T[]): T | null {
  return rows.find((r) => urgentAlertType(r.response_type, r.kid_response_type) === null) ??
    rows[0] ?? null;
}

/** The part of an `alerts` row that repeat detection needs. */
export interface PriorAlert {
  id: string;
  type: string;
  created_at: string;
  data: Record<string, unknown> | null;
}

export interface UrgentPlan {
  /**
   * send:   a new request.
   * resend: the same request, but the earlier attempt told nobody (or stopped
   *         before saying whether it had). Alert again on the same alert row.
   * skip:   the same request, and someone in the family already has it.
   */
  action: "send" | "resend" | "skip";
  prior: PriorAlert | null;
}

/**
 * Compares when the requests were made, not when they arrived: an offline
 * replay can land hours after the attempt it repeats. Only an attempt recorded
 * as having reached someone suppresses a repeat, so a crash or a total delivery
 * failure costs a duplicate alert and never a missing one.
 */
export function planUrgentAlert(
  priorAlerts: PriorAlert[],
  type: UrgentAlertType,
  occurredAt: Date,
): UrgentPlan {
  const matches = priorAlerts.filter((a) => {
    if (a.type !== type) return false;
    const recorded = a.data?.occurred_at;
    const at = Date.parse(typeof recorded === "string" ? recorded : a.created_at);
    return Math.abs(at - occurredAt.getTime()) <= URGENT_DEDUP_WINDOW_MS;
  });
  const reached = matches.find((a) => a.data?.reached === true);
  if (reached) return { action: "skip", prior: reached };
  if (matches.length > 0) return { action: "resend", prior: matches[0] };
  return { action: "send", prior: null };
}

/**
 * What the receiver's app is told, and whether the escalation stands down.
 *
 * reached: someone in the family has it on their phone.
 * retry:   nobody has it, or the owner may not. Answered with a 503: installed
 *          apps retry on that, and then tell the receiver it was not sent and to
 *          call.
 * nobody:  the family never had a channel to try. Retrying cannot help, so the check-in is
 *          accepted as before, with `alerted: false`.
 *
 * In the last two the pending request stays open, so escalation goes on.
 */
export type UrgentOutcome = "reached" | "retry" | "nobody";

export function urgentOutcome(facts: {
  reached: number;
  /**
   * How many of `reached` were reached by email alone. An inbox can go unread
   * for hours, so an accepted email does not tell someone asking for help that
   * their family knows: they are answered "not sent" and told to call. The email
   * is not sent again on the retry, and the alert stays open.
   */
  emailedOnly?: number;
  /** A send or lookup failed, or the channels the family had are all dead. */
  retryable: boolean;
  /** The owner or the viewers could not be read, so someone may be missing. */
  recipientsUnknown: boolean;
}): UrgentOutcome {
  if (facts.recipientsUnknown) return "retry";
  const emailedOnly = facts.emailedOnly ?? 0;
  if (facts.reached > emailedOnly) return "reached";
  return facts.retryable || emailedOnly > 0 ? "retry" : "nobody";
}

/**
 * Title and message for an urgent alert. `sentOn` is set for a request that was
 * delivered late, so it says when it was made instead of implying it just was.
 */
export function buildUrgentAlertText(
  type: UrgentAlertType,
  displayName: string,
  sentOn: string | null,
): { title: string; message: string } {
  const suffix = sentOn
    ? ` This was sent on ${sentOn}; their phone was offline until now.`
    : "";
  return type === "need_help"
    ? {
      title: "Help Requested",
      message: `${displayName} checked in but indicated they need help.${suffix}`,
    }
    : {
      title: "Call Requested",
      message: `${displayName} checked in and is asking you to call them.${suffix}`,
    };
}

export function buildUrgentSMS(message: string): string {
  return `Daily OK Urgent: ${message} Open the Daily OK app for details. Reply STOP to opt out.`;
}

const running = new Map<string, Promise<unknown>>();

/** Longer than a normal attempt takes, with every provider timing out. */
export const EXCLUSIVE_WAIT_MS = 25_000;

/**
 * Run `fn` after any earlier call with the same key has settled. A client retry
 * can arrive while the first attempt is still sending; waiting lets it see
 * whether that attempt reached anyone. In-memory, like the rate limiter: fine
 * for the single-container deploy, and with more containers the cost of an
 * overlap is a duplicate alert.
 *
 * The wait is bounded: an attempt stuck on a dead connection must not hold back
 * every later request for help from the same person.
 */
export async function runExclusive<T>(
  key: string,
  fn: () => Promise<T>,
  maxWaitMs = EXCLUSIVE_WAIT_MS,
): Promise<T> {
  const previous = running.get(key);
  const current = previous ? settledOrAfter(previous, maxWaitMs).then(fn) : fn();
  running.set(key, current);
  try {
    return await current;
  } finally {
    if (running.get(key) === current) running.delete(key);
  }
}

/** Resolves once `work` has settled either way, or after `ms`. */
function settledOrAfter(work: Promise<unknown>, ms: number): Promise<void> {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    const done = () => {
      clearTimeout(timer);
      resolve();
    };
    work.then(done, done);
  });
}
