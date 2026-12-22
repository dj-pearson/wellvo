// Called by the notify-failure jobs through actions/github-script. The first
// failure of a workflow opens an issue; later ones comment on it while it is
// open. Titles start with `CI Failure: <name>`, which also matches the
// one-issue-per-commit titles used before this existed.
const LABEL = 'ci-failure';

async function openIssues({ github, context, name }) {
  const prefix = `CI Failure: ${name}`;
  // Only people with triage rights can label, so the filter also keeps a
  // stranger's issue with a matching title from collecting the reports.
  const open = await github.paginate(github.rest.issues.listForRepo, {
    ...context.repo, state: 'open', labels: LABEL, sort: 'created', direction: 'desc', per_page: 100,
  });
  return open.filter((issue) => !issue.pull_request &&
    (issue.title === prefix || issue.title.startsWith(`${prefix} `)));
}

module.exports = async function reportCiFailure({ github, context, core, name, note, closesItself, quietMs = 0 }) {
  const { owner, repo } = context.repo;
  const prefix = `CI Failure: ${name}`;
  const body = [
    `- **Workflow:** ${name}`,
    `- **Branch:** ${context.ref}`,
    `- **Commit:** ${context.sha}`,
    `- **Run:** ${context.serverUrl}/${owner}/${repo}/actions/runs/${context.runId}`,
    ...(note ? ['', note] : []),
  ].join('\n');

  const [existing] = await openIssues({ github, context, name });
  if (existing) {
    // For a check that runs every few minutes. updated_at moves with each comment.
    if (Date.now() - Date.parse(existing.updated_at) < quietMs) {
      core.notice(`Issue #${existing.number} is open and was updated recently, no comment added`);
      return existing.number;
    }
    await github.rest.issues.createComment({
      owner, repo, issue_number: existing.number, body: `Failed again.\n\n${body}`,
    });
    core.notice(`Commented on open issue #${existing.number}`);
    return existing.number;
  }
  const created = await github.rest.issues.create({
    owner, repo, title: prefix, labels: [LABEL],
    body: `${body}\n\nLater failures of this workflow are added here as comments. ${
      closesItself ? 'It closes by itself on recovery.' : 'Close the issue once it is fixed.'}`,
  });
  core.notice(`Opened issue #${created.data.number}`);
  return created.data.number;
};

// For checks that can tell when the problem is over. Returns the closed numbers.
module.exports.closeOnRecovery = async function closeOnRecovery({ github, context, core, name, note }) {
  const { owner, repo } = context.repo;
  const closed = [];
  for (const { number } of await openIssues({ github, context, name })) {
    await github.rest.issues.createComment({
      owner, repo, issue_number: number,
      body: `Recovered. ${note}\n\n- **Run:** ${context.serverUrl}/${owner}/${repo}/actions/runs/${context.runId}`,
    });
    await github.rest.issues.update({
      owner, repo, issue_number: number, state: 'closed', state_reason: 'completed',
    });
    core.notice(`Closed issue #${number}`);
    closed.push(number);
  }
  return closed;
};
