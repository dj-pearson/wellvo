// node --test scripts/tests/
const test = require('node:test');
const assert = require('node:assert/strict');
const report = require('../../.github/scripts/report-ci-failure.cjs');

function run(openIssues, name = 'Edge Functions Deploy') {
  const calls = { created: [], commented: [], queries: [] };
  const issues = {
    listForRepo: () => {},
    create: async (a) => { calls.created.push(a); return { data: { number: 900 } }; },
    createComment: async (a) => { calls.commented.push(a); },
  };
  const github = {
    rest: { issues },
    paginate: async (_fn, query) => { calls.queries.push(query); return openIssues; },
  };
  const context = {
    repo: { owner: 'o', repo: 'r' }, ref: 'refs/heads/main', sha: 'abc1234', runId: 7, serverUrl: 'https://gh.test',
  };
  return report({ github, context, core: { notice() {} }, name }).then((number) => ({ ...calls, number }));
}

test('the first failure opens one labelled issue', async () => {
  const r = await run([]);
  assert.equal(r.created.length, 1);
  assert.equal(r.commented.length, 0);
  assert.deepEqual(r.created[0].labels, ['ci-failure']);
  assert.match(r.created[0].body, /actions\/runs\/7/);
  assert.equal(r.queries[0].state, 'open');
  assert.equal(r.queries[0].labels, 'ci-failure');
});

test('a repeat failure comments on the issue the first one opened', async () => {
  const first = await run([]);
  const r = await run([{ number: 900, title: first.created[0].title }]);
  assert.equal(r.created.length, 0);
  assert.equal(r.commented[0].issue_number, 900);
  assert.match(r.commented[0].body, /actions\/runs\/7/);
});

test('an issue in the old per-commit title style is reused', async () => {
  const r = await run([{ number: 12, title: 'CI Failure: Edge Functions Deploy \u2014 d4472ba' }]);
  assert.equal(r.created.length, 0);
  assert.equal(r.commented[0].issue_number, 12);
});

test('another workflow, or a pull request, does not absorb the report', async () => {
  const r = await run([
    { number: 1, title: 'CI Failure: Supabase Migrations' },
    { number: 2, title: 'CI Failure: Edge Functions Deployment' },
    { number: 3, title: 'CI Failure: Edge Functions Deploy', pull_request: {} },
  ]);
  assert.equal(r.commented.length, 0);
  assert.equal(r.created.length, 1);
});
