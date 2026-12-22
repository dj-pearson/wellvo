/** Which check-in window a text answers (TOP-015). Pure. */

export interface OpenRequest {
  id: string;
  slot_key: string | null;
  created_at: string;
}

export interface TextSchedule {
  timezone: string | null;
  schedule_type: string | null;
  custom_schedule: Record<string, unknown> | null;
}

/** How far from a window an unasked-for "OK" still counts for it. */
const NEAR_MINUTES = 120;

/**
 * The window of the newest open request: the prompt they are looking at. With nothing
 * open, the nearest window of the day, as in the apps (CheckInSlots.kt), but only if
 * it is near: the apps show which window a tap is for, and a text sent at 3pm must not
 * quietly answer for 8pm. Null is a check-in for the day.
 */
export function answeredSlot(open: OpenRequest[], schedule: TextSchedule, at: Date): string | null {
  if (open.length > 0) {
    return open.reduce((a, b) => (Date.parse(b.created_at) > Date.parse(a.created_at) ? b : a)).slot_key;
  }
  if (schedule.schedule_type !== "custom") return null;
  let parts: Record<string, string>;
  try {
    parts = Object.fromEntries(
      new Intl.DateTimeFormat("en-US", {
        timeZone: schedule.timezone ?? "America/New_York",
        weekday: "short",
        hour: "2-digit",
        minute: "2-digit",
        hourCycle: "h23",
      }).formatToParts(at).map((p) => [p.type, p.value]),
    );
  } catch {
    return null;
  }
  const multi = schedule.custom_schedule?.multiTimes as Record<string, unknown> | undefined;
  const times = multi?.[parts.weekday.toLowerCase()];
  if (!Array.isArray(times) || times.length < 2) return null;
  const now = Number(parts.hour) * 60 + Number(parts.minute);
  let best: { key: string; away: number } | null = null;
  for (const time of times) {
    const match = /^(\d{1,2}):(\d{2})/.exec(String(time));
    if (!match) continue;
    const away = Math.abs(Number(match[1]) * 60 + Number(match[2]) - now);
    if (away <= NEAR_MINUTES && (!best || away < best.away)) {
      best = { key: `${match[1].padStart(2, "0")}:${match[2]}`, away };
    }
  }
  return best?.key ?? null;
}
