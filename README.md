# Jira Codex for macOS

Jira Codex is a native SwiftUI app that watches Jira Cloud for tickets assigned to you, asks Codex
to create a read-only implementation plan, and waits for your explicit local approval before
implementing anything in an isolated Git worktree.

It requires no Jira administrator changes, webhook, public tunnel, GitHub token, or Python. Ticket
state is stored in MySQL, which can run locally in Docker or on a cloud database.

## Safety model

The app enforces this workflow:

```text
Poll Jira with your existing permissions
                ↓
Detect a new assignment
                ↓
Codex analyzes the configured repository read-only
                ↓
You open and review the Markdown plan
                ↓
You click Approve & Implement
                ↓
Revalidate Jira ticket and repository versions
                ↓
Create a <ticket-key> branch and isolated worktree
                ↓
Resume Codex with write access inside that worktree only
                ↓
Review locally — no commit, push, merge, deploy, or Jira write
```

Jira descriptions are labeled as untrusted data in both prompts. Jira and MySQL passwords are
stored in macOS Keychain. Ticket state is kept in MySQL.

See [the architecture and plan review](docs/ARCHITECTURE.md) for the detailed design.

## Requirements

- macOS 14 or newer;
- Xcode or Apple Command Line Tools with Swift 6;
- Git;
- Codex CLI installed and authenticated (`codex --version`);
- MySQL 8-compatible database;
- Jira Cloud URL, Atlassian email, and an API token allowed by your organization;
- permission to use Jira content and repository code with Codex.

## Build the Mac app

```bash
./scripts/build-app.sh
```

The packaged app is created at:

```text
dist/Jira Codex.app
```

Move it to `/Applications`, open it, and approve the macOS notification prompt. The local
development build is ad-hoc signed; use an Apple Developer ID signature and notarization before
distributing it to other Macs.

If Command Line Tools reports that its compiler and SDK do not match, update Xcode/Command Line
Tools so the compiler and SDK come from the same release before building.

## Set up on another Mac

A Git clone contains the source code, not an installed macOS application. Build the app on each
Mac where you want to run it.

### 1. Install prerequisites

The new Mac must run macOS 14 or newer. Install Apple Command Line Tools:

```bash
xcode-select --install
```

Install Docker Desktop, Git, and the Codex CLI, then authenticate the Codex CLI. Verify the
required tools:

```bash
swift --version
git --version
docker --version
codex --version
```

### 2. Clone and build Jira Codex

```bash
git clone <repository-url>
cd jira-automation
./scripts/build-app.sh
```

The packaged application is created at:

```text
dist/Jira Codex.app
```

Install it in Applications:

```bash
ditto "dist/Jira Codex.app" "/Applications/Jira Codex.app"
```

Open `/Applications/Jira Codex.app`. Because the local development build is ad-hoc signed rather
than notarized, macOS may require you to right-click the app and select **Open** on its first
launch.

### 3. Start a local MySQL database

From the cloned repository:

```bash
docker compose up -d mysql
docker compose ps
```

The default `compose.yaml` connection is:

```text
Host:      127.0.0.1
Port:      33067
Database:  jira_codex
Username:  jira_codex
Password:  jira_codex
TLS:       off
```

Port `33067` avoids conflicts with another MySQL server that may already use port `3306`. To expose
the container on port `3306` instead:

```bash
MYSQL_PORT=3306 docker compose up -d mysql
```

### 4. Configure the application

Open **Jira Codex → Settings** and configure:

- Jira Cloud URL, Atlassian email, API token, and JQL;
- MySQL host, port, database, username, password, and TLS setting;
- absolute path to the repository Codex should analyze and modify;
- repository default branch;
- Codex executable name or absolute path;
- worktree, report, and log directories.

Saving Settings tests the database connection and automatically creates or migrates the required
MySQL tables.

### 5. Understand what is not copied by Git

Cloning the repository does not transfer:

- the local MySQL Docker volume or its ticket history;
- Jira and MySQL credentials stored in macOS Keychain;
- application settings stored in macOS UserDefaults;
- generated reports and logs;
- existing Git worktrees.

When using a cloud MySQL database, configure the same cloud connection on the new Mac. When moving
a local database, export it with `mysqldump` on the old Mac and import it into MySQL on the new Mac.
Copy reports or logs separately only when you need their history; create new worktrees through the
app rather than copying old ones.

### 6. Install future updates

After pulling new source changes, quit Jira Codex, rebuild it, and replace the installed app:

```bash
git pull
./scripts/build-app.sh
ditto "dist/Jira Codex.app" "/Applications/Jira Codex.app"
```

## Start MySQL in Docker

For local development, start the included MySQL service:

```bash
docker compose up -d mysql
docker compose ps
```

Its default app credentials are:

```text
Host:      127.0.0.1
Port:      33067
Database:  jira_codex
Username:  jira_codex
Password:  jira_codex
TLS:       off
```

Override any value with `MYSQL_PORT`, `MYSQL_DATABASE`, `MYSQL_USER`, `MYSQL_PASSWORD`, or
`MYSQL_ROOT_PASSWORD`. The named Docker volume keeps database data across container restarts.

## Configure

Open **Jira Codex → Settings** and enter:

- Jira site URL, such as `https://company.atlassian.net`;
- Atlassian account email;
- Jira API token;
- project-bounded JQL;
- MySQL host, port, database, username, password, and TLS choice;
- absolute path to one local Git repository;
- local default branch;
- Codex executable name or absolute path;
- absolute directories for worktrees, reports, and logs.

Saving Settings first tests MySQL and creates the app's tables if they do not exist. A connection
or schema error leaves Settings open so it can be corrected. For a cloud database, enter its host
and port and enable TLS as required by the provider.

The app resolves `codex` from standard Homebrew paths and common Node managers including NVM,
Volta, asdf, mise, fnm, and nodenv. Settings shows the resolved absolute path; use **Choose…** if
your installation is elsewhere.

A recommended JQL is:

```jql
project = PROJ
AND assignee = currentUser()
AND statusCategory != Done
AND updated >= -14d
ORDER BY updated DESC
```

The first successful poll is a silent baseline by default. Enable **Process existing tickets on
first sync** only when you want every currently assigned ticket to notify and analyze immediately.

The app's menu-bar item remains available when its window is closed. After moving the app to
`/Applications`, enable **Launch Jira Codex at login** for continuous polling while your Mac is
awake.

## Use

1. Click **Check Jira**.
2. Select a ticket.
3. Wait for automatic analysis, or click **Analyze**.
4. Open and review the generated plan.
5. Click **Approve & Implement** and confirm the native approval dialog.
6. When Codex finishes, reveal the worktree and review its diff and checks locally.

Approval is rejected when the ticket changed, is no longer assigned to you, moved to Done, or the
repository base advanced after analysis. Reanalyze in that case.

## Processes and live logs

Open **Processes** in the main toolbar to see every analysis and implementation process launched by
Jira Codex. The process center shows the ticket, stage, PID, elapsed time, state, resolved
executable, and exit code.

- Select a process to follow its readable activity feed in real time.
- Switch to **Raw** to inspect the original Codex JSONL and diagnostics.
- Use **Stop** for one process or **Stop All** for every app-managed process.
- Use **Reveal Event Log** or **Reveal Diagnostics** to open the underlying files in Finder.
- Use **Clear Finished** to remove completed history from the process center.

Different Jira tickets can analyze or implement concurrently. The app prevents overlapping Analyze
and Approve operations only when they target the same ticket.

Stopping first sends a graceful termination signal to the selected Codex process and its child
processes. Processes that do not exit within three seconds are force-stopped. **Stop All** affects
only processes launched by Jira Codex; Codex sessions started from Terminal or other apps are never
targeted.

## Where data is stored

Ticket state is stored in these MySQL tables:

```text
jira_codex_tickets
jira_codex_service_state
```

Non-secret settings are stored in macOS UserDefaults. Jira and MySQL passwords are stored in macOS
Keychain.

Worktrees, reports, and logs use the directories selected in Settings. Their defaults are:

```text
~/Library/Application Support/JiraCodex/worktrees/
~/Library/Application Support/JiraCodex/reports/
~/Library/Application Support/JiraCodex/logs/
```

Reports contain Markdown output plus Codex JSONL and stderr files. The logs directory contains
`jira-codex.log`, which records polling and workflow outcomes without credentials.

## Development

Build:

```bash
swift build
```

Run the full test suite on a matching Xcode/Command Line Tools installation:

```bash
swift test
```

Run the dependency-free executable core checks:

```bash
swift run JiraCodexCoreChecks
```

The checks cover ADF rendering, input and branch safety, process execution, and ticket assignment
state. The Swift Testing suite additionally covers Jira responses, pagination, stale analysis, job
recovery, prompts, and Codex event parsing.
