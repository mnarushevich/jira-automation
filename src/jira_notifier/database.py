from __future__ import annotations

import os
from collections.abc import Iterable, Iterator
from datetime import UTC, datetime

from sqlalchemy import (
    Boolean,
    DateTime,
    Integer,
    String,
    Text,
    create_engine,
    inspect,
    select,
    text,
    update,
)
from sqlalchemy.orm import DeclarativeBase, Mapped, Session, mapped_column, sessionmaker

from jira_notifier.domain import JiraIssue, JiraIssueDetails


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
    analysis_status: Mapped[str] = mapped_column(
        String(32), nullable=False, default="not_requested"
    )
    branch_name: Mapped[str | None] = mapped_column(String(255))
    worktree_path: Mapped[str | None] = mapped_column(Text)
    report_path: Mapped[str | None] = mapped_column(Text)
    codex_thread_id: Mapped[str | None] = mapped_column(String(255))
    analysis_error: Mapped[str | None] = mapped_column(Text)
    analysis_started_at: Mapped[datetime | None] = mapped_column(DateTime)
    analysis_completed_at: Mapped[datetime | None] = mapped_column(DateTime)
    analysis_pid: Mapped[int | None] = mapped_column(Integer)
    analysis_codex_pid: Mapped[int | None] = mapped_column(Integer)
    implementation_status: Mapped[str] = mapped_column(
        String(32), nullable=False, default="not_approved"
    )
    implementation_report_path: Mapped[str | None] = mapped_column(Text)
    implementation_error: Mapped[str | None] = mapped_column(Text)
    implementation_started_at: Mapped[datetime | None] = mapped_column(DateTime)
    implemented_at: Mapped[datetime | None] = mapped_column(DateTime)
    implementation_pid: Mapped[int | None] = mapped_column(Integer)
    implementation_codex_pid: Mapped[int | None] = mapped_column(Integer)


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
        auto_analyze: bool = False,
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
                        analysis_status="not_requested",
                        implementation_status="not_approved",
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
                    if auto_analyze:
                        ticket.analysis_status = "pending"
                        ticket.analysis_error = None
                        ticket.analysis_started_at = None
                        ticket.analysis_completed_at = None
                        ticket.analysis_pid = None
                        ticket.analysis_codex_pid = None
                        ticket.implementation_status = "not_approved"
                        ticket.implementation_error = None
                        ticket.implementation_started_at = None
                        ticket.implemented_at = None
                        ticket.implementation_pid = None
                        ticket.implementation_codex_pid = None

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

    def ensure_ticket(
        self,
        issue: JiraIssueDetails,
        *,
        now: datetime | None = None,
    ) -> None:
        """Upsert one ticket without changing assignment state for any other ticket."""
        observed_at = _as_naive_utc(now or datetime.now(UTC))
        with self._session_factory.begin() as session:
            ticket = session.get(Ticket, issue.key)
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
                    analysis_status="not_requested",
                    implementation_status="not_approved",
                )
                session.add(ticket)
            else:
                ticket.jira_issue_id = issue.issue_id
                ticket.summary = issue.summary
                ticket.status = issue.status
                ticket.assignee_account_id = issue.assignee_account_id
                ticket.jira_updated_at = issue.updated_at
                ticket.last_seen_at = observed_at

    def get_ticket(self, issue_key: str) -> Ticket | None:
        with self._session_factory() as session:
            ticket = session.get(Ticket, issue_key)
            return self._detached_copy(ticket) if ticket is not None else None

    def request_analysis(self, issue_key: str, *, force: bool = False) -> None:
        with self._session_factory.begin() as session:
            ticket = session.get(Ticket, issue_key)
            if ticket is None:
                raise KeyError(f"Unknown Jira ticket: {issue_key}")
            if ticket.analysis_status in {"running", "canceling"}:
                raise ValueError(f"Analysis is already running for {issue_key}")
            if ticket.analysis_status == "completed" and not force:
                raise ValueError(
                    f"Analysis already exists for {issue_key}; use --force to replace it"
                )
            ticket.analysis_status = "pending"
            ticket.analysis_error = None
            ticket.analysis_started_at = None
            ticket.analysis_completed_at = None
            ticket.analysis_pid = None
            ticket.analysis_codex_pid = None
            ticket.codex_thread_id = None
            ticket.implementation_status = "not_approved"
            ticket.implementation_error = None
            ticket.implementation_started_at = None
            ticket.implemented_at = None
            ticket.implementation_pid = None
            ticket.implementation_codex_pid = None

    def pending_analysis_keys(self) -> list[str]:
        with self._session_factory() as session:
            query = (
                select(Ticket.issue_key)
                .where(Ticket.analysis_status == "pending")
                .order_by(Ticket.first_seen_at, Ticket.issue_key)
            )
            return list(session.scalars(query))

    def claim_analysis(
        self,
        issue_key: str,
        *,
        now: datetime | None = None,
    ) -> bool:
        started_at = _as_naive_utc(now or datetime.now(UTC))
        with self._session_factory.begin() as session:
            result = session.execute(
                update(Ticket)
                .where(Ticket.issue_key == issue_key, Ticket.analysis_status == "pending")
                .values(
                    analysis_status="running",
                    analysis_started_at=started_at,
                    analysis_pid=os.getpid(),
                    analysis_codex_pid=None,
                )
            )
            return result.rowcount == 1

    def recover_interrupted_analyses(self) -> int:
        with self._session_factory.begin() as session:
            query = select(Ticket).where(Ticket.analysis_status.in_({"running", "canceling"}))
            recovered = 0
            for ticket in session.scalars(query):
                if process_is_running(ticket.analysis_pid):
                    continue
                canceled = ticket.analysis_status == "canceling"
                ticket.analysis_status = "canceled" if canceled else "pending"
                ticket.analysis_pid = None
                ticket.analysis_codex_pid = None
                ticket.analysis_error = (
                    "Canceled by user"
                    if canceled
                    else "Previous jira-codex process stopped during analysis"
                )
                recovered += 1
            return recovered

    def mark_analysis_codex_started(self, issue_key: str, pid: int) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            if ticket.analysis_status != "running":
                raise ValueError(f"Analysis is not running for {issue_key}")
            ticket.analysis_codex_pid = pid

    def mark_analysis_prepared(
        self,
        issue_key: str,
        *,
        branch_name: str,
        worktree_path: str,
        report_path: str,
    ) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            ticket.branch_name = branch_name
            ticket.worktree_path = worktree_path
            ticket.report_path = report_path

    def mark_analysis_thread_started(self, issue_key: str, thread_id: str) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            ticket.codex_thread_id = thread_id

    def mark_analysis_completed(
        self,
        issue_key: str,
        *,
        branch_name: str,
        worktree_path: str,
        report_path: str,
        codex_thread_id: str,
        now: datetime | None = None,
    ) -> None:
        completed_at = _as_naive_utc(now or datetime.now(UTC))
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            ticket.analysis_status = "completed"
            ticket.branch_name = branch_name
            ticket.worktree_path = worktree_path
            ticket.report_path = report_path
            ticket.codex_thread_id = codex_thread_id
            ticket.analysis_error = None
            ticket.analysis_completed_at = completed_at
            ticket.analysis_pid = None
            ticket.analysis_codex_pid = None

    def mark_analysis_failed(self, issue_key: str, error: str) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            canceled = ticket.analysis_status == "canceling"
            ticket.analysis_status = "canceled" if canceled else "failed"
            ticket.analysis_error = "Canceled by user" if canceled else error
            ticket.analysis_pid = None
            ticket.analysis_codex_pid = None

    def mark_implementation_running(
        self,
        issue_key: str,
        *,
        report_path: str,
        now: datetime | None = None,
    ) -> None:
        started_at = _as_naive_utc(now or datetime.now(UTC))
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            ticket.implementation_status = "running"
            ticket.implementation_report_path = report_path
            ticket.implementation_error = None
            ticket.implementation_started_at = started_at
            ticket.implementation_pid = os.getpid()
            ticket.implementation_codex_pid = None

    def mark_implementation_codex_started(self, issue_key: str, pid: int) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            if ticket.implementation_status != "running":
                raise ValueError(f"Implementation is not running for {issue_key}")
            ticket.implementation_codex_pid = pid

    def mark_implementation_completed(
        self,
        issue_key: str,
        *,
        report_path: str,
        now: datetime | None = None,
    ) -> None:
        implemented_at = _as_naive_utc(now or datetime.now(UTC))
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            ticket.implementation_status = "completed"
            ticket.implementation_report_path = report_path
            ticket.implementation_error = None
            ticket.implemented_at = implemented_at
            ticket.implementation_pid = None
            ticket.implementation_codex_pid = None

    def mark_implementation_failed(self, issue_key: str, error: str) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            canceled = ticket.implementation_status == "canceling"
            ticket.implementation_status = "canceled" if canceled else "failed"
            ticket.implementation_error = "Canceled by user" if canceled else error
            ticket.implementation_pid = None
            ticket.implementation_codex_pid = None

    def recover_interrupted_implementations(self) -> int:
        with self._session_factory.begin() as session:
            query = select(Ticket).where(
                Ticket.implementation_status.in_({"running", "canceling"})
            )
            recovered = 0
            for ticket in session.scalars(query):
                if process_is_running(ticket.implementation_pid):
                    continue
                canceled = ticket.implementation_status == "canceling"
                ticket.implementation_status = "canceled" if canceled else "failed"
                ticket.implementation_pid = None
                ticket.implementation_codex_pid = None
                ticket.implementation_error = (
                    "Canceled by user"
                    if canceled
                    else "Previous jira-codex process stopped during implementation; approve again"
                )
                recovered += 1
            return recovered

    def active_codex_jobs(self) -> list[Ticket]:
        with self._session_factory() as session:
            query = select(Ticket).where(
                (Ticket.analysis_status.in_({"running", "canceling"}))
                | (Ticket.implementation_status.in_({"running", "canceling"}))
            )
            query = query.order_by(Ticket.issue_key)
            return [self._detached_copy(ticket) for ticket in session.scalars(query)]

    def mark_codex_canceling(self, issue_key: str, phase: str) -> None:
        with self._session_factory.begin() as session:
            ticket = self._require_ticket(session, issue_key)
            if phase == "analysis":
                if ticket.analysis_status not in {"running", "canceling"}:
                    raise ValueError(f"Analysis is not running for {issue_key}")
                ticket.analysis_status = "canceling"
                return
            if phase == "implementation":
                if ticket.implementation_status not in {"running", "canceling"}:
                    raise ValueError(f"Implementation is not running for {issue_key}")
                ticket.implementation_status = "canceling"
                return
            raise ValueError(f"Unknown Codex phase: {phase}")

    @staticmethod
    def _require_ticket(session: Session, issue_key: str) -> Ticket:
        ticket = session.get(Ticket, issue_key)
        if ticket is None:
            raise KeyError(f"Unknown Jira ticket: {issue_key}")
        return ticket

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
            analysis_status=ticket.analysis_status,
            branch_name=ticket.branch_name,
            worktree_path=ticket.worktree_path,
            report_path=ticket.report_path,
            codex_thread_id=ticket.codex_thread_id,
            analysis_error=ticket.analysis_error,
            analysis_started_at=ticket.analysis_started_at,
            analysis_completed_at=ticket.analysis_completed_at,
            analysis_pid=ticket.analysis_pid,
            analysis_codex_pid=ticket.analysis_codex_pid,
            implementation_status=ticket.implementation_status,
            implementation_report_path=ticket.implementation_report_path,
            implementation_error=ticket.implementation_error,
            implementation_started_at=ticket.implementation_started_at,
            implemented_at=ticket.implemented_at,
            implementation_pid=ticket.implementation_pid,
            implementation_codex_pid=ticket.implementation_codex_pid,
        )


class Database:
    def __init__(self, url: str) -> None:
        self.engine = create_engine(url, pool_pre_ping=True)
        self.session_factory = sessionmaker(self.engine, expire_on_commit=False)

    def create_schema(self) -> None:
        Base.metadata.create_all(self.engine)
        self._add_workflow_columns()

    def _add_workflow_columns(self) -> None:
        """Small built-in migration for databases created by the notification-only MVP."""
        definitions = {
            "analysis_status": "VARCHAR(32) NOT NULL DEFAULT 'not_requested'",
            "branch_name": "VARCHAR(255) NULL",
            "worktree_path": "TEXT NULL",
            "report_path": "TEXT NULL",
            "codex_thread_id": "VARCHAR(255) NULL",
            "analysis_error": "TEXT NULL",
            "analysis_started_at": "DATETIME NULL",
            "analysis_completed_at": "DATETIME NULL",
            "analysis_pid": "INTEGER NULL",
            "analysis_codex_pid": "INTEGER NULL",
            "implementation_status": "VARCHAR(32) NOT NULL DEFAULT 'not_approved'",
            "implementation_report_path": "TEXT NULL",
            "implementation_error": "TEXT NULL",
            "implementation_started_at": "DATETIME NULL",
            "implemented_at": "DATETIME NULL",
            "implementation_pid": "INTEGER NULL",
            "implementation_codex_pid": "INTEGER NULL",
        }
        existing = {column["name"] for column in inspect(self.engine).get_columns("tickets")}
        missing = [(name, ddl) for name, ddl in definitions.items() if name not in existing]
        if not missing:
            return
        with self.engine.begin() as connection:
            for name, ddl in missing:
                connection.execute(text(f"ALTER TABLE tickets ADD COLUMN {name} {ddl}"))

    def close(self) -> None:
        self.engine.dispose()


def _as_naive_utc(value: datetime) -> datetime:
    if value.tzinfo is None:
        return value
    return value.astimezone(UTC).replace(tzinfo=None)


def process_is_running(pid: int | None) -> bool:
    if pid is None or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def iter_tickets(session_factory: sessionmaker[Session]) -> Iterator[Ticket]:
    """Test/debug helper that streams all stored tickets in key order."""
    with session_factory() as session:
        yield from session.scalars(select(Ticket).order_by(Ticket.issue_key))
