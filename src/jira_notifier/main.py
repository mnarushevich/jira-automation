from __future__ import annotations

import argparse
import logging
import signal
import threading
from uuid import uuid4

from pydantic import ValidationError

from jira_notifier.config import Settings
from jira_notifier.database import Database, TicketRepository
from jira_notifier.jira import JiraClient
from jira_notifier.notifier import MacOSNotifier
from jira_notifier.service import AssignmentNotifierService


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Poll Jira and notify when a ticket is newly assigned to the current user."
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--once",
        action="store_true",
        help="Run one polling cycle and exit.",
    )
    mode.add_argument(
        "--test-notification",
        action="store_true",
        help="Display a sample persistent popup without contacting Jira or MySQL.",
    )
    return parser


def main() -> None:
    args = build_parser().parse_args()
    if args.test_notification:
        test_key = f"JIRA-TEST-{uuid4().hex[:6].upper()}"
        MacOSNotifier().notify_assignment(
            issue_key=test_key,
            summary="Notification settings test",
            issue_url=f"https://example.invalid/browse/{test_key}",
        )
        return

    try:
        settings = Settings()  # type: ignore[call-arg]
    except ValidationError as error:
        raise SystemExit(f"Invalid configuration:\n{error}") from error

    logging.basicConfig(
        level=getattr(logging, settings.log_level),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    database = Database(settings.database_url.get_secret_value())
    database.create_schema()
    repository = TicketRepository(database.session_factory)

    stop_event = threading.Event()

    def request_stop(_signum: int, _frame: object) -> None:
        stop_event.set()

    signal.signal(signal.SIGINT, request_stop)
    signal.signal(signal.SIGTERM, request_stop)

    try:
        with JiraClient(
            base_url=settings.jira_base_url_string,
            email=settings.jira_email,
            api_token=settings.jira_api_token.get_secret_value(),
            timeout_seconds=settings.http_timeout_seconds,
            page_size=settings.jira_page_size,
        ) as jira:
            service = AssignmentNotifierService(
                search_issues=jira.search_assigned_issues,
                repository=repository,
                notifier=MacOSNotifier(),
                jira_base_url=settings.jira_base_url_string,
                jql=settings.jira_jql,
                poll_interval_seconds=settings.poll_interval_seconds,
                notify_on_initial_sync=settings.notify_on_initial_sync,
            )
            if args.once:
                service.poll_once()
            else:
                service.run_forever(stop_event)
    finally:
        database.close()


if __name__ == "__main__":
    main()
