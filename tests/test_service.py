from __future__ import annotations

from dataclasses import dataclass, field

from jira_notifier.database import TicketRepository
from jira_notifier.domain import JiraIssue
from jira_notifier.service import AssignmentNotifierService


def issue(key: str, summary: str = "A ticket") -> JiraIssue:
    return JiraIssue(
        issue_id=key.removeprefix("OPS-"),
        key=key,
        summary=summary,
        status="To Do",
        assignee_account_id="me",
        updated_at="2026-07-19T00:00:00.000+0000",
    )


@dataclass
class FakeNotifier:
    sent: list[str] = field(default_factory=list)
    fail: bool = False

    def notify_assignment(self, *, issue_key: str, summary: str, issue_url: str) -> None:
        del summary, issue_url
        if self.fail:
            raise RuntimeError("notification unavailable")
        self.sent.append(issue_key)


def build_service(
    repository: TicketRepository,
    notifier: FakeNotifier,
    current_results: list[JiraIssue],
    *,
    notify_on_initial_sync: bool = False,
) -> AssignmentNotifierService:
    return AssignmentNotifierService(
        search_issues=lambda _jql: list(current_results),
        repository=repository,
        notifier=notifier,
        jira_base_url="https://example.atlassian.net",
        jql="assignee = currentUser()",
        poll_interval_seconds=30,
        notify_on_initial_sync=notify_on_initial_sync,
    )


def test_initial_sync_stores_existing_tickets_without_notifying(
    repository: TicketRepository,
) -> None:
    notifier = FakeNotifier()
    results = [issue("OPS-1")]
    service = build_service(repository, notifier, results)

    assert service.poll_once() == 0
    assert notifier.sent == []
    assert repository.pending_notifications() == []


def test_new_ticket_after_initial_sync_notifies_once(repository: TicketRepository) -> None:
    notifier = FakeNotifier()
    results: list[JiraIssue] = []
    service = build_service(repository, notifier, results)
    service.poll_once()

    results.append(issue("OPS-2", "New work"))
    assert service.poll_once() == 1
    assert service.poll_once() == 0
    assert notifier.sent == ["OPS-2"]


def test_ticket_reassigned_to_user_notifies_again(repository: TicketRepository) -> None:
    notifier = FakeNotifier()
    results = [issue("OPS-3")]
    service = build_service(repository, notifier, results)
    service.poll_once()

    results.clear()
    service.poll_once()
    results.append(issue("OPS-3"))

    assert service.poll_once() == 1
    assert notifier.sent == ["OPS-3"]


def test_failed_notification_remains_pending_for_retry(repository: TicketRepository) -> None:
    notifier = FakeNotifier()
    results: list[JiraIssue] = []
    service = build_service(repository, notifier, results)
    service.poll_once()
    results.append(issue("OPS-4"))

    notifier.fail = True
    assert service.poll_once() == 0
    assert [ticket.issue_key for ticket in repository.pending_notifications()] == ["OPS-4"]

    notifier.fail = False
    assert service.poll_once() == 1
    assert notifier.sent == ["OPS-4"]


def test_initial_sync_can_be_configured_to_notify(repository: TicketRepository) -> None:
    notifier = FakeNotifier()
    service = build_service(
        repository,
        notifier,
        [issue("OPS-5")],
        notify_on_initial_sync=True,
    )

    assert service.poll_once() == 1
    assert notifier.sent == ["OPS-5"]
