// Called every 10 minutes by dispatch-probe.yml. Reads /health/dispatch and
// opens, comments on or closes the one `CI Failure: Dispatch Health` issue.
const report = require('./report-ci-failure.cjs');

const NAME = 'Dispatch Health';
const RUNBOOK = 'docs/runbooks/dispatch-stopped.md';
// The probe runs every 10 minutes; an outage would mail that often too.
const COMMENT_EVERY_MS = 6 * 60 * 60 * 1000;
const STATUSES = ['ok', 'stale', 'degraded', 'unknown'];

const number = (value, unit = '') => typeof value === 'number' ? `${value}${unit}` : 'not measured';

/**
 * One reading: { verdict: 'ok' | 'unmeasured' | 'failing', detail }. Only a 200
 * that says "ok" is ok. `detail` goes into a public issue, so it is built from
 * known fields, never from the raw answer.
 */
async function readHealth(url, fetchFn = fetch) {
  let response;
  let body = null;
  try {
    response = await fetchFn(url, { signal: AbortSignal.timeout(15_000), redirect: 'error' });
    body = await response.json();
  } catch {
    if (!response) return { verdict: 'failing', detail: 'No answer from the edge functions.' };
  }
  const status = body && STATUSES.includes(body.status) ? body.status : null;
  if (!status) return { verdict: 'failing', detail: `HTTP ${response.status}, not an answer from /health/dispatch.` };
  const detail = `HTTP ${response.status}, status \`${status}\`, newest tick age ` +
    `${number(body.newest_tick_age_seconds, ' s')}, last-hour success ratio ${number(body.outbox_success_ratio_last_hour)}.`;
  if (response.status !== 200) return { verdict: 'failing', detail };
  if (status === 'ok') return { verdict: 'ok', detail };
  return { verdict: status === 'unknown' ? 'unmeasured' : 'failing', detail };
}

module.exports = async function probe({
  github, context, core, url, fetchFn, attempts = 3, waitMs = 20_000,
}) {
  let reading;
  // A deploy restarts the container for a few seconds, which is not an outage.
  for (let i = 1; i <= attempts; i++) {
    reading = await readHealth(url, fetchFn);
    core.info(`Reading ${i}: ${reading.verdict}. ${reading.detail}`);
    if (reading.verdict !== 'failing') break;
    if (i < attempts) await new Promise((resolve) => setTimeout(resolve, waitMs));
  }
  const args = { github, context, core, name: NAME };
  if (reading.verdict === 'failing') {
    await report({
      ...args, closesItself: true, quietMs: COMMENT_EVERY_MS,
      note: `${reading.detail}\n\nCheck-in prompts or escalations may not be going out. What to check first: \`${RUNBOOK}\``,
    });
  } else if (reading.verdict === 'ok') {
    await report.closeOnRecovery({ ...args, note: reading.detail });
  }
  // Unmeasured: the jobs run but nothing was sent this hour. Not an alarm, and
  // not proof that an open one is over.
  return reading;
};
