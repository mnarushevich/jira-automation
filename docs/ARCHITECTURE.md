# Jira Codex native architecture

## Plan review

The shared plan has the right trust boundaries:

- poll Jira locally instead of exposing a webhook;
- analyze automatically with a read-only Codex sandbox;
- require explicit local approval before writing code;
- isolate implementation in a Git worktree;
- never push, merge, deploy, or write back to Jira.

The Python-specific parts were not a good fit for the requested native app. The Swift rewrite
replaces FastAPI/Typer, `.env` secrets, a runtime-compiled Objective-C popup manager, and a separate
launchd plist with macOS frameworks. MySQL remains the durable state store and can be local or
cloud-hosted.

## Components

```text
SwiftUI dashboard + menu bar
            |
            v
      AutomationService
       /      |       \
      v       v        v
 Jira REST   MySQL    UserNotifications
  URLSession  state       macOS
      |
      v
 Read-only Codex analysis
      |
 explicit local approval
      v
 codex/* Git worktree
      |
      v
 Workspace-write Codex implementation
```

- `JiraCodexMac` owns SwiftUI windows, Settings, menu-bar controls, file opening, and Launch at
  Login.
- `JiraCodexCore` contains Jira parsing, MySQL state, Keychain access, process execution, prompts,
  worktree safety, and workflow orchestration.
- `TicketStore` is an actor so state transitions are serialized.
- `AutomationService` is an actor and allows only one implementation at a time.
- `ProcessRunner` executes argument arrays directly; ticket text is never interpolated into a shell
  command.

## State and files

Durable ticket and polling state is stored in MySQL:

```text
jira_codex_tickets
jira_codex_service_state
```

The worktree, report, and log roots are independently configurable. Defaults are:

```text
~/Library/Application Support/JiraCodex/
├── reports/<repository>/<issue>/{analysis,implementation}.{md,jsonl,stderr.log}
├── worktrees/<repository>/<issue>/
└── logs/jira-codex.log
```

The Jira API token and MySQL password are stored separately in macOS Keychain. Other settings are
stored in UserDefaults. MySQL values are always passed as bound query parameters.

## Approval checks

Before implementation the app verifies:

1. analysis completed and its report and Codex thread still exist;
2. the issue is still assigned to the authenticated Jira user;
3. the issue is not in the Done status category;
4. Jira's `updated` value matches the analyzed version;
5. the configured base branch commit matches the analyzed repository commit;
6. the worktree is below the app-owned worktree root;
7. the branch starts with `codex/`;
8. no other implementation is currently running.

If fetching `origin` advances the configured base branch, approval stops and requires a new
analysis. This prevents implementation against repository state the plan never inspected.

## Deliberate first-release limits

- One Jira site, one JQL scope, and one repository.
- One implementation job at a time.
- Attachments are not downloaded.
- The app does not alter Jira, commit, push, merge, deploy, or open pull requests.
- Polling runs while the app is running. Install the packaged app and enable Launch at Login for
  continuous use.
