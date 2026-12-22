/**
 * Send one alert to several people over every channel they have, and record what
 * happened to each of them (TOP-001; written so escalation-tick can use it too,
 * TOP-006).
 *
 * No I/O of its own: the caller passes it in, so the outcome rules can be tested
 * without APNs, Twilio or a database. alert-delivery.ts holds the real wiring.
 */

export interface AlertRecipient {
  userId: string;
  /** "receiver" is the person who missed the check-in: escalation step 1. */
  role: "receiver" | "owner" | "viewer";
}

export interface PushToken {
  token: string;
  platform: string;
}

export interface SendResult {
  success: boolean;
  statusCode?: number;
  reason?: string;
  /** The same send would fail again, so nothing should retry it. */
  final?: boolean;
}

export interface AlertLogRow {
  user_id: string;
  checkin_request_id: string | null;
  type: "escalation" | "owner_alert" | "viewer_alert";
  status: "sent" | "failed";
  error_message: string | null;
}

export interface AlertDeps {
  /** Active tokens. Throws when they cannot be read. */
  getPushTokens(userId: string): Promise<PushToken[]>;
  sendPush(token: PushToken, recipient: AlertRecipient): Promise<SendResult>;
  deactivateToken(token: PushToken, userId: string): Promise<void>;
  /** Phone number or null. Throws when it cannot be read. */
  getPhone(userId: string): Promise<string | null>;
  sendSMS(phone: string, recipient: AlertRecipient): Promise<SendResult>;
  /** Null when this person gets no email: not a channel, so not a failure. */
  sendEmail?(recipient: AlertRecipient): Promise<SendResult | null>;
  writeLog(row: AlertLogRow): Promise<void>;
}

export interface AlertOptions {
  sms: boolean;
  /** Set only when the alert is about that request: retries key off it. */
  checkinRequestId?: string | null;
  timeoutMs?: number;
}

export interface FanOutResult {
  rows: AlertLogRow[];
  /** People at least one channel accepted the alert for. */
  reached: number;
  /** Of those, the people who have it in their inbox and nowhere else. */
  emailedOnly: number;
  /**
   * Something that might work next time did not work now, as opposed to there
   * being nothing to try (no push token, no phone number).
   */
  retryable: boolean;
  /** Same, counting only the people not reached on their phone. */
  unreachedRetryable: boolean;
  /** A text was refused for good. Not retryable, but not "nothing to try" either. */
  smsRefused: boolean;
  /** Same, for an email. */
  emailRefused: boolean;
}

export const LOG_TYPE: Record<AlertRecipient["role"], AlertLogRow["type"]> = {
  receiver: "escalation",
  owner: "owner_alert",
  viewer: "viewer_alert",
};

/** Why a channel did not work. */
export interface ChannelFailure {
  reason: string;
  retryable: boolean;
  smsRefused?: boolean;
  emailRefused?: boolean;
}

/** One provider that never answers must not hold up everyone else's alert. */
export const SEND_TIMEOUT_MS = 10_000;

const MAX_ERROR_LENGTH = 500;

/**
 * Starts the error_message of a "sent" row when only the email was accepted.
 * planResend reads it: an inbox can go unread for hours, so the phone is still
 * worth another try.
 */
export const EMAIL_ONLY = "by email only";

/** Owner first, then each viewer once. Never the person the alert is about. */
export function selectAlertRecipients(
  ownerId: string | null | undefined,
  viewerIds: string[],
  subjectId: string,
): AlertRecipient[] {
  const seen = new Set([subjectId.toLowerCase()]);
  const recipients: AlertRecipient[] = [];
  const add = (userId: string, role: AlertRecipient["role"]) => {
    const key = userId.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    recipients.push({ userId, role });
  };
  if (ownerId) add(ownerId, "owner");
  for (const id of viewerIds) add(id, "viewer");
  return recipients;
}

/**
 * The provider says this token will never work again.
 *
 * Only what names the token counts. Not every APNs 400: most mean the request
 * was wrong. Not a bare FCM 404 either: a wrong project id answers one too. And
 * not FCM's INVALID_ARGUMENT, which a bad payload also gets.
 */
export function isDeadToken(result: SendResult): boolean {
  if (result.success) return false;
  // APNs Unregistered and ExpiredToken. FCM never answers 410.
  if (result.statusCode === 410) return true;
  if (result.statusCode === 400) {
    return result.reason === "BadDeviceToken" || result.reason === "DeviceTokenNotForTopic";
  }
  return result.reason === "UNREGISTERED";
}

function errorText(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

async function withTimeout<T>(work: Promise<T>, ms: number): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`no response within ${ms}ms`)), ms);
  });
  try {
    return await Promise.race([work, timeout]);
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Push to every device one person has. `failure` is null when any of them
 * accepted it. Never throws.
 */
export async function pushToDevices(
  tokens: PushToken[],
  send: (token: PushToken) => Promise<SendResult>,
  deactivate: (token: PushToken) => Promise<void>,
  ms: number = SEND_TIMEOUT_MS,
): Promise<{ sent: number; failed: number; failure: ChannelFailure | null }> {
  if (tokens.length === 0) {
    return { sent: 0, failed: 0, failure: { reason: "no active push tokens", retryable: false } };
  }

  // Per token: apns.ts throws on a network or signing error, and one bad device
  // must not abandon the others.
  const results = await Promise.all(tokens.map(async (t): Promise<SendResult> => {
    try {
      return await withTimeout(send(t), ms);
    } catch (error) {
      return { success: false, reason: errorText(error) };
    }
  }));

  for (let i = 0; i < results.length; i++) {
    if (!results[i].success && isDeadToken(results[i])) {
      await deactivate(tokens[i]).catch(() => {});
    }
  }
  const sent = results.filter((x) => x.success).length;
  const failed = results.length - sent;
  if (sent > 0) return { sent, failed, failure: null };
  const reasons = [...new Set(results.map((x) => x.reason || "unknown error"))];
  return {
    sent,
    failed,
    failure: {
      reason: `push failed on ${failed} device(s): ${reasons.join(", ")}`,
      retryable: !results.every(isDeadToken),
    },
  };
}

/** Each channel returns null when it worked, else why it did not. */
async function tryPush(r: AlertRecipient, deps: AlertDeps, ms: number): Promise<ChannelFailure | null> {
  let tokens: PushToken[];
  try {
    tokens = await withTimeout(deps.getPushTokens(r.userId), ms);
  } catch (error) {
    return { reason: `push token lookup failed: ${errorText(error)}`, retryable: true };
  }
  const { failure } = await pushToDevices(
    tokens,
    (t) => deps.sendPush(t, r),
    (t) => deps.deactivateToken(t, r.userId),
    ms,
  );
  return failure;
}

async function trySMS(r: AlertRecipient, deps: AlertDeps, ms: number): Promise<ChannelFailure | null> {
  try {
    const phone = await withTimeout(deps.getPhone(r.userId), ms);
    if (!phone) return { reason: "SMS: no phone number on file", retryable: false };
    const result = await withTimeout(deps.sendSMS(phone, r), ms);
    if (result.success) return null;
    const refused = result.final === true;
    return {
      reason: `SMS failed: ${result.reason || "unknown error"}`,
      retryable: !refused,
      smsRefused: refused,
    };
  } catch (error) {
    return { reason: `SMS failed: ${errorText(error)}`, retryable: true };
  }
}

/** Undefined when this person gets no email. */
async function tryEmail(
  r: AlertRecipient,
  deps: AlertDeps,
  ms: number,
): Promise<ChannelFailure | null | undefined> {
  if (!deps.sendEmail) return undefined;
  try {
    const result = await withTimeout(deps.sendEmail(r), ms);
    if (!result) return undefined;
    if (result.success) return null;
    const refused = result.final === true;
    return {
      reason: `email failed: ${result.reason || "unknown error"}`,
      retryable: !refused,
      emailRefused: refused,
    };
  } catch (error) {
    return { reason: `email failed: ${errorText(error)}`, retryable: true };
  }
}

/**
 * The log row for one person. "sent" means at least one channel accepted the
 * alert; a channel that did not work is named either way.
 */
export function buildAlertLogRow(
  recipient: AlertRecipient,
  channels: (ChannelFailure | null)[],
  checkinRequestId: string | null,
): AlertLogRow {
  const failures = channels.filter((c): c is ChannelFailure => c !== null).map((c) => c.reason);
  const delivered = failures.length < channels.length;
  return {
    user_id: recipient.userId,
    checkin_request_id: checkinRequestId,
    type: LOG_TYPE[recipient.role],
    status: delivered ? "sent" : "failed",
    error_message: failures.length > 0
      ? failures.join("; ").slice(0, MAX_ERROR_LENGTH)
      : null,
  };
}

/** Never throws: a failure for one person is their log row, not an exception. */
export async function fanOutAlert(
  recipients: AlertRecipient[],
  deps: AlertDeps,
  options: AlertOptions,
): Promise<FanOutResult> {
  const ms = options.timeoutMs ?? SEND_TIMEOUT_MS;
  let retryable = false;
  let unreachedRetryable = false;
  let smsRefused = false;
  let emailRefused = false;
  let emailedOnly = 0;
  const rows = await Promise.all(recipients.map(async (r) => {
    const emailing = tryEmail(r, deps, ms);
    const direct = await Promise.all([
      tryPush(r, deps, ms),
      ...(options.sms ? [trySMS(r, deps, ms)] : []),
    ]);
    const email = await emailing;
    const channels = email === undefined ? direct : [...direct, email];
    const onPhone = direct.includes(null);
    const row = buildAlertLogRow(r, channels, options.checkinRequestId ?? null);
    if (email === null && !onPhone) {
      emailedOnly++;
      row.error_message = `${EMAIL_ONLY}; ${row.error_message}`.slice(0, MAX_ERROR_LENGTH);
    }
    if (channels.some((c) => c?.retryable)) {
      retryable = true;
      if (!onPhone) unreachedRetryable = true;
    }
    if (channels.some((c) => c?.smsRefused)) smsRefused = true;
    if (channels.some((c) => c?.emailRefused)) emailRefused = true;
    await deps.writeLog(row).catch(() => {});
    return row;
  }));
  return {
    rows,
    reached: rows.filter((r) => r.status === "sent").length,
    retryable,
    unreachedRetryable,
    emailedOnly,
    smsRefused,
    emailRefused,
  };
}
