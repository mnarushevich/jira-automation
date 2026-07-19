from __future__ import annotations

from collections.abc import Iterable, Iterator
from datetime import UTC, datetime

from sqlalchemy import Boolean, DateTime, String, Text, create_engine, select
from sqlalchemy.orm import DeclarativeBase, Mapped, Session, mapped_column, sessionmaker

from jira_notifier.domain import JiraIssue


class Base(DeclarativeBase):
    pass


class Ticket(Base):
    __tablename__ = "tickets"

    issue_key: Mapped[str] = mapped_column(String(64), primary_key=True)
    jira_issue_id: Mapped[str] = mapped_column(String(64), unique=True, nullable=False)
    summary: Mapped[str] = mapped_column(Text, nullable=False)
    status: Mapped[str] = mapped_column(String(255), nullable=False)
    assignee_account_id: Mapped[str | None] = mapped_column(String(255))
    jira_updated_at: Mapped[str | None] = mapped_column(String(64))
    first_seen_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)
    last_seen_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)
    currently_assigned: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)
    notification_status: Mapped[str] = mapped_column(String(32), nullable=False)
    notified_at: Mapped[datetime | None] = mapped_column(DateTime)


class ServiceState(Base):
    __tablename__ = "service_state"

    name: Mapped[str] = mapped_column(String(64), primary_key=True)
    initial_sync_completed: Mapped[bool] = mapped_column(Boolean, nullable=False, default=False)
    last_successful_poll_at: Mapped[datetime | None] = mapped_column(DateTime)


class TicketRepository:
    """Persists assignment state and notification delivery state."""

    STATE_NAME = "jira-poller"

    def __init__(self, session_factory: sessionmaker[Session]) -> None:
        self._session_factory = session_factory

    def synchronize(
        self,
        issues: Iterable[JiraIssue],
        *,
        notify_on_initial_sync: bool,
        now: datetime | None = None,
    ) -> None:
        observed_at = _as_naive_utc(now or datetime.now(UTC))
        issue_list = list(issues)
        observed_keys = {issue.key for issue in issue_list}

        with self._session_factory.begin() as session:
            state = session.get(ServiceState, self.STATE_NAME)
            if state is None:
                state = ServiceState(name=self.STATE_NAME, initial_sync_completed=False)
                session.add(state)

            initial_sync = not state.initial_sync_completed
            for issue in issue_list:
                ticket = session.get(Ticket, issue.key)
                is_new_assignment = ticket is None or not ticket.currently_assigned
                if ticket is None:
                    ticket = Ticket(
                        issue_key=issue.key,
                        jira_issue_id=issue.issue_id,
                        summary=issue.summary,
                        status=issue.status,
                        assignee_account_id=issue.assignee_account_id,
                        jira_updated_at=issue.updated_at,
                        first_seen_at=observed_at,
                        last_seen_at=observed_at,
                        currently_assigned=True,
                        notification_status="suppressed",
                    )
                    session.add(ticket)

                ticket.jira_issue_id = issue.issue_id
                ticket.summary = issue.summary
                ticket.status = issue.status
                ticket.assignee_account_id = issue.assignee_account_id
                ticket.jira_updated_at = issue.updated_at
                ticket.last_seen_at = observed_at
                ticket.currently_assigned = True

                should_notify = is_new_assignment and (notify_on_initial_sync or not initial_sync)
                if should_notify:
                    ticket.notification_status = "pending"
                    ticket.notified_at = None

            assigned_query = select(Ticket).where(Ticket.currently_assigned.is_(True))
            for ticket in session.scalars(assigned_query):
                if ticket.issue_key not in observed_keys:
                    ticket.currently_assigned = False

            state.initial_sync_completed = True
            state.last_successful_poll_at = observed_at

    def pending_notifications(self) -> list[Ticket]:
        with self._session_factory() as session:
            query = (
                select(Ticket)
                .where(Ticket.notification_status == "pending")
                .order_by(Ticket.first_seen_at, Ticket.issue_key)
            )
            return [self._detached_copy(ticket) for ticket in session.scalars(query)]

    def mark_notified(self, issue_key: str, *, now: datetime | None = None) -> None:
        notified_at = _as_naive_utc(now or datetime.now(UTC))
        with self._session_factory.begin() as session:
            ticket = session.get(Ticket, issue_key)
            if ticket is None:
                raise KeyError(f"Unknown Jira ticket: {issue_key}")
            ticket.notification_status = "sent"
            ticket.notified_at = notified_at

    @staticmethod
    def _detached_copy(ticket: Ticket) -> Ticket:
        return Ticket(
            issue_key=ticket.issue_key,
            jira_issue_id=ticket.jira_issue_id,
            summary=ticket.summary,
            status=ticket.status,
            assignee_account_id=ticket.assignee_account_id,
            jira_updated_at=ticket.jira_updated_at,
            first_seen_at=ticket.first_seen_at,
            last_seen_at=ticket.last_seen_at,
            currently_assigned=ticket.currently_assigned,
            notification_status=ticket.notification_status,
            notified_at=ticket.notified_at,
        )


class Database:
    def __init__(self, url: str) -> None:
        self.engine = create_engine(url, pool_pre_ping=True)
        self.session_factory = sessionmaker(self.engine, expire_on_commit=False)

    def create_schema(self) -> None:
        Base.metadata.create_all(self.engine)

    def close(self) -> None:
        self.engine.dispose()


def _as_naive_utc(value: datetime) -> datetime:
    if value.tzinfo is None:
        return value
    return value.astimezone(UTC).replace(tzinfo=None)


def iter_tickets(session_factory: sessionmaker[Session]) -> Iterator[Ticket]:
    """Test/debug helper that streams all stored tickets in key order."""
    with session_factory() as session:
        yield from session.scalars(select(Ticket).order_by(Ticket.issue_key))
