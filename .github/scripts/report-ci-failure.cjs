// Called by the notify-failure jobs through actions/github-script. The first
// failure of a workflow opens an issue; later ones comment on it while it is
// open. Titles start with `CI Failure: <name>`, which also matches the
// one-issue-per-commit titles used before this existed.
const LABEL = 'ci-failure';

module.exports = async function reportCiFailure({ github, context, core, name, note }) {
  const { owner, repo } = context.repo;
  const prefix = `CI Failure: ${name}`;
  const body = [
    `- **Workflow:** ${name}`,
    `- **Branch:** ${context.ref}`,
    `- **Commit:** ${context.sha}`,
    `- **Run:** ${context.serverUrl}/${owner}/${repo}/actions/runs/${context.runId}`,
    ...(note ? ['', note] : []),
  ].join('\n');

  // Only people with triage rights can label, so the filter also keeps a
  // stranger's issue with a matching title from collecting the reports.
  const open = await github.paginate(github.rest.issues.listForRepo, {
    owner, repo, state: 'open', labels: LABEL, sort: 'created', direction: 'desc', per_page: 100,
  });
  const existing = open.find((issue) => !issue.pull_request &&
    (issue.title === prefix || issue.title.startsWith(`${prefix} `)));

  if (existing) {
    await github.rest.issues.createComment({
      owner, repo, issue_number: existing.number, body: `Failed again.\n\n${body}`,
    });
    core.notice(`Commented on open issue #${existing.number}`);
    return existing.number;
  }
  const created = await github.rest.issues.create({
    owner, repo, title: prefix, labels: [LABEL],
    body: `${body}\n\nLater failures of this workflow are added here as comments. Close the issue once it is fixed.`,
  });
  core.notice(`Opened issue #${created.data.number}`);
  return created.data.number;
};
