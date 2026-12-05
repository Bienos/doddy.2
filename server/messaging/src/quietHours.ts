// Quiet hours (ADR-750 unit U4, ADR-754): no scheduled call rings inside them, in the user's own
// time zone, unless the user switched on "Call even in quiet hours" on that call's card. Times are
// read on the wall clock of the zone through Intl, so a day that changes between summer and
// winter time is handled by the platform's time zone data, not by arithmetic here.

/** Minutes after local midnight. A window whose start is after its end crosses midnight. */
export interface QuietHours { start: number; end: number }

/** Mirrored in docs/trust/config/doddy_rules.yaml (contact_policy.quiet_hours_default). */
export const QUIET_HOURS_DEFAULT: QuietHours = { start: 21 * 60, end: 8 * 60 };
/** Used when the iPhone hasn't told the server its zone yet. */
export const DEFAULT_TIME_ZONE = "Europe/Warsaw";

/** "HH:MM" (24-hour) to minutes after midnight; undefined for anything else. */
export function parseClock(text: string): number | undefined {
  const m = /^([01]\d|2[0-3]):([0-5]\d)$/.exec(text);
  return m ? Number(m[1]) * 60 + Number(m[2]) : undefined;
}

export const formatClock = (minutes: number) =>
  `${String(Math.floor(minutes / 60)).padStart(2, "0")}:${String(minutes % 60).padStart(2, "0")}`;

/** An IANA zone name this server's time zone data knows, such as Europe/Warsaw. */
export function isValidTimeZone(zone: string): boolean {
  if (!zone || zone.length > 64 || !/^[A-Za-z0-9_+\-/]+$/.test(zone)) return false;
  try {
    new Intl.DateTimeFormat("en-GB", { timeZone: zone });
    return true;
  } catch {
    return false;
  }
}

/** The wall-clock time of `at` in `zone`, as minutes after midnight. */
export function localMinutes(at: Date, zone: string): number {
  const parts = new Intl.DateTimeFormat("en-GB", { timeZone: zone, hour: "2-digit", minute: "2-digit", hourCycle: "h23" })
    .formatToParts(at);
  const value = (type: string) => Number(parts.find((p) => p.type === type)?.value ?? "0");
  return value("hour") * 60 + value("minute");
}

export function inQuietHours(at: Date, zone: string, quiet: QuietHours = QUIET_HOURS_DEFAULT): boolean {
  return minutesInQuietHours(localMinutes(at, zone), quiet);
}

/** Whether a wall-clock time (minutes after midnight) is inside quiet hours, whatever the day. */
export function minutesInQuietHours(m: number, quiet: QuietHours = QUIET_HOURS_DEFAULT): boolean {
  if (quiet.start === quiet.end) return false;
  return quiet.start < quiet.end ? m >= quiet.start && m < quiet.end : m >= quiet.start || m < quiet.end;
}

/**
 * When quiet hours are over on the wall clock of `zone`: `at` itself when it is outside them, else the first moment
 * their end (08:00 by default) shows on the zone's clock. A summer-time change in between moves the wall clock by an
 * hour, so the answer is checked against the zone's own clock and corrected, rather than counted in fixed minutes.
 */
export function quietHoursEnd(at: Date, zone: string, quiet: QuietHours = QUIET_HOURS_DEFAULT): Date {
  const now = localMinutes(at, zone);
  if (!minutesInQuietHours(now, quiet)) return at;
  let t = at.getTime() - (at.getTime() % 60_000) + ((quiet.end - now + 1440) % 1440) * 60_000;
  for (let i = 0; i < 2; i++) {
    const off = ((localMinutes(new Date(t), zone) - quiet.end + 720) % 1440 + 1440) % 1440 - 720; // signed, in minutes
    if (off === 0) break;
    t -= off * 60_000;
  }
  return new Date(t);
}

/** "18:05" in `zone`, for notifications about a call. */
export const localClock = (at: Date, zone: string) => formatClock(localMinutes(at, zone));
