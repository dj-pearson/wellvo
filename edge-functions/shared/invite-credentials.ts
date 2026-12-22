/** What every invite is made of, whoever it is for. */

/** The secret in an invite link: 64 hex digits. */
export function generateInviteToken(): string {
  const bytes = new Uint8Array(32);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Generate a cryptographically random 6-digit pairing code (100000-999999).
 * Used for iPad / alternate-device setup where phone auto-join isn't possible.
 */
export function generatePairingCode(): string {
  const bytes = new Uint8Array(4);
  crypto.getRandomValues(bytes);
  const num = ((bytes[0] << 24) | (bytes[1] << 16) | (bytes[2] << 8) | bytes[3]) >>> 0;
  // Map to 100000-999999 range
  const code = 100000 + (num % 900000);
  return String(code);
}

/**
 * Validate phone number: E.164 international format or US formats.
 * E.164: +[1-9][0-9]{1,14}
 * US: (xxx) xxx-xxxx, xxx-xxx-xxxx, +1xxxxxxxxxx, xxxxxxxxxx
 */
export function isValidPhone(phone: string): boolean {
  const stripped = phone.replace(/[\s\-().]/g, "");
  // E.164 international format
  if (/^\+[1-9]\d{1,14}$/.test(stripped)) return true;
  // US number without country code (10 digits starting with 2-9)
  if (/^[2-9]\d{9}$/.test(stripped)) return true;
  // US number with leading 1 (11 digits)
  if (/^1[2-9]\d{9}$/.test(stripped)) return true;
  return false;
}
