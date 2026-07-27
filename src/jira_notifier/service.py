from __future__ import annotations

import logging
import threading
from collections.abc import Callable

from jira_notifier.database import TicketRepository
from jira_notifier.domain import JiraIssue
from jira_notifier.notifier import Notifier
from jira_notifier.workflow import AnalysisScheduler

logger = logging.getLogger(__name__)


class AssignmentNotifierService:
    def __init__(
        self,
        *,
        search_issues: Callable[[str], list[JiraIssue]],
        repository: TicketRepository,
        notifier: Notifier,
        jira_base_url: str,
        jql: str,
        poll_interval_seconds: float,
        notify_on_initial_sync: bool,
        auto_analyze: bool = False,
        analysis_scheduler: AnalysisScheduler | None = None,
    ) -> None:
        self._search_issues = search_issues
        self._repository = repository
        self._notifier = notifier
        self._jira_base_url = jira_base_url.rstrip("/")
        self._jql = jql
        self._poll_interval_seconds = poll_interval_seconds
        self._notify_on_initial_sync = notify_on_initial_sync
        self._auto_analyze = auto_analyze
        self._analysis_scheduler = analysis_scheduler

    def poll_once(self) -> int:
        issues = self._search_issues(self._jql)
        self._repository.synchronize(
            issues,
            notify_on_initial_sync=self._notify_on_initial_sync,
            auto_analyze=self._auto_analyze,
        )

        sent = 0
        for ticket in self._repository.pending_notifications():
            issue_url = f"{self._jira_base_url}/browse/{ticket.issue_key}"
            try:
                self._notifier.notify_assignment(
                    issue_key=ticket.issue_key,
                    summary=ticket.summary,
                    issue_url=issue_url,
                )
            except Exception:
                logger.exception("Could not notify for Jira ticket %s", ticket.issue_key)
                continue

            self._repository.mark_notified(ticket.issue_key)
            sent += 1
            logger.info("Notified for newly assigned Jira ticket %s", ticket.issue_key)

        if self._analysis_scheduler is not None:
            self._analysis_scheduler.schedule_pending()

        logger.info(
            "Jira poll completed: %d assigned ticket(s), %d notification(s)",
            len(issues),
            sent,
        )
        return sent

    def run_forever(self, stop_event: threading.Event) -> None:
        logger.info("Starting Jira polling every %.1f seconds", self._poll_interval_seconds)
        while not stop_event.is_set():
            try:
                self.poll_once()
            except Exception:
                logger.exception("Jira polling cycle failed")
            stop_event.wait(self._poll_interval_seconds)
