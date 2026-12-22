// node --test scripts/tests/
// Real HTTP server, stand-in GitHub that remembers its issues.
const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const probe = require('../../.github/scripts/probe-dispatch-health.cjs');

const TITLE = 'CI Failure: Dispatch Health';
const body = (status, age = 30, ratio = 1) =>
  ({ status, newest_tick_age_seconds: age, outbox_success_ratio_last_hour: ratio });

function fakeGithub(issues = []) {
  const comments = [];
  const api = {
    listForRepo: () => {},
    create: async (a) => {
      issues.push({ number: issues.length + 1, state: 'open', title: a.title, labels: a.labels, body: a.body,
        updated_at: new Date().toISOString() });
      return { data: { number: issues.length } };
    },
    createComment: async (a) => { comments.push(a); },
    update: async (a) => { Object.assign(issues.find((i) => i.number === a.issue_number), { state: a.state }); },
  };
  const github = {
    rest: { issues: api },
    paginate: async (_fn, q) => issues.filter((i) => i.state === q.state && i.labels.includes(q.labels)),
  };
  return { github, issues, comments };
}
const context = {
  repo: { owner: 'o', repo: 'r' }, ref: 'refs/heads/main', sha: 'abc1234', runId: 7, serverUrl: 'https://gh.test',
};
const core = { notice() {}, info() {} };

/** Serves `answers` in turn, repeating the last; probes once. */
async function run(gh, ...answers) {
  let hits = 0;
  const server = http.createServer((_req, res) => {
    const [status, payload] = answers[Math.min(hits++, answers.length - 1)];
    res.writeHead(status, { 'Content-Type': 'application/json' });
    res.end(typeof payload === 'string' ? payload : JSON.stringify(payload));
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const url = `http://127.0.0.1:${server.address().port}/health/dispatch`;
  try {
    return { ...await probe({ github: gh.github, context, core, url, waitMs: 1 }), hits };
  } finally {
    server.closeAllConnections();
    await new Promise((r) => server.close(r));
  }
}

test('an outage opens one issue, comments while it lasts and closes on recovery', async () => {
  const gh = fakeGithub();
  await run(gh, [503, body('stale', 700)]);
  assert.equal(gh.issues.length, 1);
  assert.equal(gh.issues[0].title, TITLE);
  assert.deepEqual(gh.issues[0].labels, ['ci-failure']);
  assert.match(gh.issues[0].body, /700 s/);
  assert.match(gh.issues[0].body, /docs\/runbooks\/dispatch-stopped\.md/);
  assert.equal(gh.comments.length, 0);

  await run(gh, [503, body('stale', 1300)]);
  assert.equal(gh.comments.length, 0, 'not every 10 minutes');

  gh.issues[0].updated_at = new Date(Date.now() - 6.1 * 60 * 60 * 1000).toISOString();
  await run(gh, [503, body('degraded', 30, 0.5)]);
  assert.equal(gh.issues.length, 1);
  assert.equal(gh.comments.length, 1);
  assert.equal(gh.issues[0].state, 'open');

  await run(gh, [200, body('ok')]);
  assert.equal(gh.issues[0].state, 'closed');
  assert.match(gh.comments[1].body, /^Recovered\./);

  await run(gh, [200, body('ok')]);
  assert.equal(gh.comments.length, 2, 'nothing to say while healthy');

  await run(gh, [503, body('stale', 700)]);
  assert.equal(gh.issues.length, 2, 'a new outage is a new issue');
});

test('only a 200 that says ok is ok', async () => {
  for (const [answer, verdict] of [
    [[200, body('ok')], 'ok'],
    [[200, body('unknown', 30, null)], 'unmeasured'],
    [[503, body('unknown', null, null)], 'failing'],
    [[503, body('ok')], 'failing'],
    [[200, body('stale', 700)], 'failing'],
    [[200, '<html>maintenance</html>'], 'failing'],
    [[200, {}], 'failing'],
    [[200, 'null'], 'failing'],
    [[401, { error: 'Unauthorized' }], 'failing'],
    [[502, 'bad gateway'], 'failing'],
  ]) {
    assert.equal((await run(fakeGithub(), answer)).verdict, verdict, JSON.stringify(answer));
  }
});

test('a server that does not answer is a failure', async () => {
  const gh = fakeGithub();
  // Port 1 on loopback refuses.
  const r = await probe({ github: gh.github, context, core, url: 'http://127.0.0.1:1/health/dispatch', waitMs: 1 });
  assert.equal(r.verdict, 'failing');
  assert.equal(gh.issues.length, 1);
});

test('a restart during the probe is not an outage', async () => {
  const gh = fakeGithub();
  const r = await run(gh, [502, 'bad gateway'], [502, 'bad gateway'], [200, body('ok')]);
  assert.deepEqual([r.verdict, r.hits, gh.issues.length], ['ok', 3, 0]);
});

test('a quiet hour neither opens nor closes anything', async () => {
  const gh = fakeGithub();
  await run(gh, [200, body('unknown', 30, null)]);
  assert.equal(gh.issues.length, 0);
  await run(gh, [503, body('stale', 700)]);
  await run(gh, [200, body('unknown', 30, null)]);
  assert.equal(gh.issues[0].state, 'open');
  assert.equal(gh.comments.length, 0);
});

test('recovery leaves the issues of other workflows open', async () => {
  const gh = fakeGithub([
    { number: 1, state: 'open', title: 'CI Failure: Edge Functions Deploy', labels: ['ci-failure'] },
    { number: 2, state: 'open', title: TITLE, labels: [] },
  ]);
  await run(gh, [200, body('ok')]);
  assert.deepEqual(gh.issues.map((i) => i.state), ['open', 'open']);
});

test('an unexpected answer is not copied into the public issue', async () => {
  const gh = fakeGithub();
  await run(gh, [500, { status: 'secret-text', error: 'secret-text' }]);
  assert.doesNotMatch(gh.issues[0].body, /secret-text/);
});
