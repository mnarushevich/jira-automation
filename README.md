# Jira Assignment Notifier

A deliberately small macOS service that:

1. polls Jira Cloud every 30 seconds for unresolved tickets assigned to the authenticated user;
2. stores ticket and assignment state in a local MySQL database;
3. displays one persistent top-right popup card when a ticket first appears as assigned to that
   user.

It does **not** run Codex, modify Jira, create branches, download attachments, or expose a webhook.

## How assignment detection works

The default JQL is:

```jql
assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC
```

On the first successful poll, existing assignments are saved as a silent baseline. From the
second poll onward, a notification is queued when either:

- a previously unseen ticket appears; or
- a stored ticket disappeared from the result set and later appears again (reassignment).

Notification delivery state is stored in MySQL. A failed notification remains pending and is
retried on the next poll. Because notification display and the database update cannot be one
atomic operation, a process crash at exactly the wrong moment can produce a duplicate
notification; it will not lose the notification.

Each ticket produces a separate popup card on the right side of the screen. Cards stack
vertically, remain visible until individually dismissed, and move into additional columns if
the screen cannot fit another row. Dismissing one card closes only that ticket and reflows the
remaining cards. **Open in Jira** opens that card's ticket in the default browser.

The service uses its own lightweight native AppKit popup manager because macOS Notification
Center can displace or group earlier desktop alerts when several notifications arrive
together. The helper is compiled automatically with the system Clang compiler the first time a
popup is needed and is then reused from the user's temporary directory.

Set `NOTIFY_ON_INITIAL_SYNC=true` if every ticket already assigned at first startup should also
produce a notification.

## Prerequisites

- macOS;
- Python 3.11 or newer;
- Apple Command Line Tools (`clang`) for the one-time native popup helper build;
- Docker Desktop or another local MySQL 8 instance;
- Jira Cloud site URL, Atlassian account email, and API token.

The service is read-only toward Jira and only sees tickets that the authenticated Jira account
can already view.

## Setup

```bash
cp .env.example .env
```

Edit `.env` with your Jira URL, email, and API token. To limit the service to one project,
replace `JIRA_JQL` with, for example:

```dotenv
JIRA_JQL=project = PROJ AND assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC
```

Start MySQL:

```bash
docker compose up -d mysql
```

Create the Python environment and install the service:

```bash
python3.11 -m venv .venv
source .venv/bin/activate
python -m pip install -e '.[dev]'
```

Run one safe baseline poll:

```bash
jira-notifier --once
```

### Test persistent stacked popups

Send a harmless sample popup. This does not contact Jira or MySQL:

```bash
jira-notifier --test-notification
```

Run it several times to verify that multiple cards remain visible simultaneously. Close each
card with its **×** button or the Escape key. No Notification Center configuration is required.

Then run continuously:

```bash
jira-notifier
```

Stop it with `Ctrl-C`. Keep the Python service on macOS rather than in Docker so it can display
notifications in the logged-in GUI session. Only MySQL runs in Docker.

## Verification

Run the automated tests and lint checks:

```bash
pytest
ruff check .
```

To inspect stored tickets:

```bash
docker compose exec mysql mysql \
  -ujira_notifier -pjira_notifier jira_notifier \
  -e 'SELECT issue_key, summary, currently_assigned, notification_status, last_seen_at FROM tickets;'
```

## Security notes

- `.env` is ignored by Git; do not commit the Jira API token.
- The popup manager accepts messages only through a user-owned local Unix socket created with
  mode `0600`.
- Prefer a project-bounded `JIRA_JQL` if you do not need assignments from every project.
- Confirm your employer permits API-token automation and local storage of Jira ticket data.
