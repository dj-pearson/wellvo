import { emailConfig } from "./email.ts";

/**
 * The body of /health. `alert_emails` is for the apps: they show the alert email
 * switch only when this server can send one.
 */
export function healthReport(commit: string | null) {
  return {
    status: "ok",
    service: "dailyok-edge-functions",
    commit,
    alert_emails: emailConfig() !== null,
  };
}
