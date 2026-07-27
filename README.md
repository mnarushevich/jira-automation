# jira-codex

`jira-codex` is a local macOS service that:

1. polls Jira Cloud every 30 seconds for unresolved tickets assigned to you;
2. stores ticket, notification, analysis, and implementation state in MySQL;
3. displays one persistent popup per newly assigned ticket;
4. starts a separate read-only Codex analysis session in an isolated Git worktree; and
5. saves the proposed implementation plan as Markdown for manual review.

Nothing is implemented until you explicitly run `jira-codex approve KAN-3`. Approval resumes the
same Codex session in the same `KAN-3` branch/worktree and leaves the changes there for your review.
The service does not merge, push, open pull requests, or modify Jira.

## Workflow

For a ticket such as `KAN-3`, the default layout is:

```text
Git branch:       KAN-3
Worktree:         ~/.jira-codex/worktrees/<repository>/KAN-3
Analysis plan:    ~/.jira-codex/reports/<repository>/KAN-3/analysis.md
Implementation:   ~/.jira-codex/reports/<repository>/KAN-3/implementation.md
```

The branch name is exactly the canonical Jira key. The worktree and Codex thread ID are stored in
MySQL, so `approve KAN-3` can continue the correct session after `jira-codex` restarts.
When a worktree is first created, the repository root's `.env` file is copied into it if present.
Reusing an existing worktree does not overwrite its local `.env`.

Read-only analyses can run concurrently, up to `MAX_ANALYSIS_AGENTS`. Approved implementations are
serialized with a repository-specific file lock. This prevents two agents from editing overlapping
files at the same time even though each ticket has its own branch and worktree.

The first successful poll is a silent baseline by default. Existing assignments are stored but are
not notified or automatically analyzed. New assignments and later reassignments trigger both. Set
`NOTIFY_ON_INITIAL_SYNC=true` to also notify and analyze every ticket present on the first poll, or
run `jira-codex analyze KAN-3` manually.

## Prerequisites

- macOS;
- Python 3.11 or newer;
- Git;
- Codex CLI installed and authenticated (`codex --version` should work);
- Apple Command Line Tools (`clang`) for the one-time popup helper build;
- Docker Desktop or another local MySQL 8 instance;
- a Jira Cloud URL, Atlassian account email, and API token.

The configured project folder must be the absolute path to a Git repository root. Its configured
`DEFAULT_BRANCH` must already exist locally.

## Setup

```bash
cp .env.example .env
```

Edit `.env` and set at least:

```dotenv
JIRA_BASE_URL=https://your-company.atlassian.net
JIRA_EMAIL=you@example.com
JIRA_API_TOKEN=your-token
DATABASE_URL=mysql+pymysql://jira_notifier:jira_notifier@127.0.0.1:33067/jira_notifier?charset=utf8mb4
REPOSITORY_PATH=/absolute/path/to/your/git/project
DEFAULT_BRANCH=main
```

To restrict polling to one project:

```dotenv
JIRA_JQL=project = PROJ AND assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC
```

Start MySQL and install the service:

```bash
docker compose up -d mysql
python3.11 -m venv .venv
source .venv/bin/activate
python -m pip install -e '.[dev]'
```

If the earlier MVP was installed in this environment, reinstalling updates the executable from
`jira-notifier` to `jira-codex`. The existing `jira_notifier` MySQL database is deliberately kept so
stored ticket state is not discarded; the new workflow columns are added automatically.

## Commands

Run one polling cycle:

```bash
jira-codex --once
```

Run continuously:

```bash
jira-codex
```

Analyze a ticket manually. `--repository` overrides `REPOSITORY_PATH` for this command and must be a
full absolute path:

```bash
jira-codex analyze KAN-3 --repository /Users/you/Projects/my-project
```

When it finishes, the command prints the `.md` plan path. Inspect it, then check saved state if
needed:

```bash
jira-codex status KAN-3
jira-codex logs KAN-3
```

Follow a running Codex analysis from a second terminal:

```bash
jira-codex logs KAN-3 --follow
```

Add `--raw` to show the original Codex JSONL stream. For an approved implementation, use
`jira-codex logs KAN-3 --implementation --follow`.

List every active Codex execution owned by this service:

```bash
jira-codex jobs
jira-codex jobs KAN-4
```

The optional ticket key filters the table to one job. The output contains one row per ticket/phase,
including the Codex session ID, isolated Codex process-group PID, wrapper PID, elapsed time, and
whether the process is alive, starting, or stale. Under the table, `jobs` prints the exact
`jira-codex logs ... --follow` command for each row. It intentionally does not include the Codex
desktop app or Codex runs started by other tools.

Use that printed command to attach a read-only terminal view to the live JSONL event stream. Do not
run `codex resume SESSION_ID` while the managed job is active: resume continues the conversation and
is not a read-only log attachment. After the job finishes, the saved session ID can be used with
`codex resume` if you intentionally want to continue that Codex conversation.

Request graceful cancellation of one managed execution, or all of them:

```bash
jira-codex kill KAN-3
jira-codex kill --all
```

Use `--force` only when a graceful cancellation does not stop the process:

```bash
jira-codex kill KAN-3 --force
```

Cancellation signals the isolated `codex exec` process group after verifying its command. It does
not kill the long-running Jira polling service, the Codex desktop app, or unrelated Codex sessions.
The ticket transitions through `canceling` to `canceled`; a canceled analysis can be requested
again, and a canceled implementation can be approved again.

`jira-codex --once` schedules analyses on background worker threads but waits for all of them before
returning. The JSONL event file is flushed continuously, and concise progress is also printed in the
terminal that launched the poll.

If you agree with the plan, implement it:

```bash
jira-codex approve KAN-3 --repository /Users/you/Projects/my-project
```

Review the resulting worktree without merging anything:

```bash
git -C /Users/you/.jira-codex/worktrees/my-project/KAN-3 status
git -C /Users/you/.jira-codex/worktrees/my-project/KAN-3 diff
```

Replace a completed plan with a fresh Codex analysis session:

```bash
jira-codex analyze KAN-3 --force
```

Test persistent stacked popups without contacting Jira or MySQL:

```bash
jira-codex --test-notification
```

Each ticket has a separate top-right popup. Popups stay visible until individually dismissed and
flow into additional columns when needed. **Open in Jira** opens the corresponding issue.

## Configuration

Important optional settings:

```dotenv
AUTO_ANALYZE=true
MAX_ANALYSIS_AGENTS=4
WORKTREES_ROOT=/Users/you/.jira-codex/worktrees
REPORTS_PATH=/Users/you/.jira-codex/reports
CODEX_COMMAND=codex
CODEX_TIMEOUT_SECONDS=3600
NOTIFY_ON_INITIAL_SYNC=false
```

Set `AUTO_ANALYZE=false` to keep notification-only behavior. `WORKTREES_ROOT`, `REPORTS_PATH`, and
`REPOSITORY_PATH` must be absolute paths. No network access is granted to Codex itself: analysis uses
a read-only sandbox and implementation uses workspace-write access limited to its ticket worktree.

## Verification

```bash
pytest
ruff check .
```

Inspect the database:

```bash
docker compose exec mysql mysql \
  -ujira_notifier -pjira_notifier jira_notifier \
  -e 'SELECT issue_key, analysis_status, branch_name, report_path, implementation_status FROM tickets;'
```

## Security notes

- `.env` is ignored by Git; never commit the Jira API token.
- Jira description content is labeled as untrusted in the Codex prompt, but you should still review
  every generated plan before approval.
- Analysis is read-only. Approval is the explicit boundary that grants the saved session write access
  to its isolated worktree.
- `jira-codex kill` only targets process-group PIDs recorded for service-managed `codex exec` runs
  and verifies the live command before sending a signal. Avoid broad commands such as `pkill codex`.
- The popup manager accepts messages only through a user-owned local Unix socket with mode `0600`.
- Prefer project-bounded JQL and confirm that your employer permits API-token automation, Codex use,
  and local storage of Jira content.
