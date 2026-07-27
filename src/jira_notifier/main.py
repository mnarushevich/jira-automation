from __future__ import annotations

import argparse
import logging
import signal
import threading
import time
from collections.abc import Callable
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from pydantic import ValidationError

from jira_notifier.config import Settings
from jira_notifier.database import Database, Ticket, TicketRepository, process_is_running
from jira_notifier.domain import JiraIssueDetails
from jira_notifier.jira import JiraClient
from jira_notifier.notifier import MacOSNotifier
from jira_notifier.process_control import (
    ProcessControlError,
    is_codex_exec_process_group,
    terminate_codex_process_group,
)
from jira_notifier.service import AssignmentNotifierService
from jira_notifier.workflow import (
    AnalysisManager,
    AnalysisScheduler,
    CodexRunner,
    GitWorktreeManager,
    WorkflowError,
    decode_codex_event,
    format_codex_event,
    validate_issue_key,
)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Notify, analyze, and implement Jira tickets with isolated Codex worktrees."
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
    commands = parser.add_subparsers(dest="command")

    analyze = commands.add_parser(
        "analyze",
        help="Analyze one Jira ticket and write a Markdown implementation plan.",
    )
    analyze.add_argument("issue_key", help="Canonical Jira key, for example KAN-3.")
    analyze.add_argument(
        "--repository",
        type=Path,
        help="Absolute path to the local Git repository (overrides REPOSITORY_PATH).",
    )
    analyze.add_argument(
        "--force",
        action="store_true",
        help="Replace an already completed analysis for this ticket.",
    )

    approve = commands.add_parser(
        "approve",
        help="Resume the ticket's Codex thread and implement its approved plan.",
    )
    approve.add_argument("issue_key", help="Canonical Jira key, for example KAN-3.")
    approve.add_argument(
        "--repository",
        type=Path,
        help="Absolute path to the local Git repository (overrides REPOSITORY_PATH).",
    )

    status = commands.add_parser("status", help="Show saved workflow state for a ticket.")
    status.add_argument("issue_key", help="Canonical Jira key, for example KAN-3.")

    logs = commands.add_parser("logs", help="Show or follow a ticket's Codex event stream.")
    logs.add_argument("issue_key", help="Canonical Jira key, for example KAN-3.")
    logs.add_argument("--follow", action="store_true", help="Wait for and follow new events.")
    logs.add_argument("--raw", action="store_true", help="Print raw Codex JSONL events.")
    logs.add_argument(
        "--implementation",
        action="store_true",
        help="Show implementation events instead of analysis events.",
    )

    jobs = commands.add_parser("jobs", help="List Codex executions managed by this service.")
    jobs.add_argument(
        "issue_key",
        nargs="?",
        help="Optionally show only the managed execution for this ticket.",
    )

    kill = commands.add_parser(
        "kill",
        help="Cancel one or all Codex executions managed by this service.",
    )
    kill.add_argument("issue_key", nargs="?", help="Ticket whose Codex execution to cancel.")
    kill.add_argument(
        "--all",
        action="store_true",
        dest="kill_all",
        help="Cancel every managed Codex execution.",
    )
    kill.add_argument(
        "--force",
        action="store_true",
        help="Use SIGKILL instead of requesting graceful termination.",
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

    settings_values = {}
    repository_override = getattr(args, "repository", None)
    if repository_override is not None:
        settings_values["repository_path"] = repository_override
    try:
        settings = Settings(**settings_values)  # type: ignore[call-arg]
    except ValidationError as error:
        raise SystemExit(f"Invalid configuration:\n{error}") from error

    logging.basicConfig(
        level=getattr(logging, settings.log_level),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    database = Database(settings.database_url.get_secret_value())
    database.create_schema()
    repository = TicketRepository(database.session_factory)

    if args.command in {"status", "logs", "jobs", "kill"}:
        try:
            if args.command == "status":
                _print_status(repository, args.issue_key)
            elif args.command == "logs":
                _show_logs(
                    repository=repository,
                    settings=settings,
                    issue_key=args.issue_key,
                    follow=args.follow,
                    raw=args.raw,
                    implementation=args.implementation,
                )
            elif args.command == "jobs":
                _print_jobs(repository, issue_key=args.issue_key)
            else:
                _kill_jobs(
                    repository,
                    issue_key=args.issue_key,
                    kill_all=args.kill_all,
                    force=args.force,
                )
        except (ProcessControlError, ValueError) as error:
            raise SystemExit(f"jira-codex: {error}") from error
        finally:
            database.close()
        return

    stop_event = threading.Event()

    def request_stop(_signum: int, _frame: object) -> None:
        stop_event.set()

    signal.signal(signal.SIGINT, request_stop)
    signal.signal(signal.SIGTERM, request_stop)

    scheduler: AnalysisScheduler | None = None
    try:
        with JiraClient(
            base_url=settings.jira_base_url_string,
            email=settings.jira_email,
            api_token=settings.jira_api_token.get_secret_value(),
            timeout_seconds=settings.http_timeout_seconds,
            page_size=settings.jira_page_size,
        ) as jira:
            if args.command in {"analyze", "approve"}:
                manager = _build_analysis_manager(
                    settings=settings,
                    repository=repository,
                    get_issue=jira.get_issue,
                )
                if args.command == "analyze":
                    report = manager.request_and_run(args.issue_key, force=args.force)
                    print(f"Analysis completed: {report}")
                else:
                    repository.recover_interrupted_implementations()
                    report = manager.approve(args.issue_key)
                    print(f"Implementation completed: {report}")
                return

            if settings.auto_analyze:
                manager = _build_analysis_manager(
                    settings=settings,
                    repository=repository,
                    get_issue=jira.get_issue,
                )
                recovered = repository.recover_interrupted_analyses()
                recovered_implementations = repository.recover_interrupted_implementations()
                if recovered:
                    logging.getLogger(__name__).warning(
                        "Recovered %d interrupted analysis job(s)", recovered
                    )
                if recovered_implementations:
                    logging.getLogger(__name__).warning(
                        "Recovered %d interrupted implementation job(s)",
                        recovered_implementations,
                    )
                scheduler = AnalysisScheduler(
                    repository=repository,
                    manager=manager,
                    max_workers=settings.max_analysis_agents,
                )

            service = AssignmentNotifierService(
                search_issues=jira.search_assigned_issues,
                repository=repository,
                notifier=MacOSNotifier(),
                jira_base_url=settings.jira_base_url_string,
                jql=settings.jira_jql,
                poll_interval_seconds=settings.poll_interval_seconds,
                notify_on_initial_sync=settings.notify_on_initial_sync,
                auto_analyze=settings.auto_analyze,
                analysis_scheduler=scheduler,
            )
            try:
                _run_polling_service(
                    service=service,
                    scheduler=scheduler,
                    stop_event=stop_event,
                    once=args.once,
                )
            finally:
                scheduler = None
    except (WorkflowError, KeyError, ValueError) as error:
        raise SystemExit(f"jira-codex: {error}") from error
    finally:
        if scheduler is not None:
            scheduler.close()
        database.close()


def _build_analysis_manager(
    *,
    settings: Settings,
    repository: TicketRepository,
    get_issue: Callable[[str], JiraIssueDetails],
) -> AnalysisManager:
    repository_path = settings.require_repository_path()
    worktrees = GitWorktreeManager(
        repository_path=repository_path,
        worktrees_root=settings.worktrees_root,
        default_branch=settings.default_branch,
    )
    codex = CodexRunner(
        command=settings.codex_command,
        timeout_seconds=settings.codex_timeout_seconds,
    )
    return AnalysisManager(
        repository=repository,
        get_issue=get_issue,
        worktrees=worktrees,
        codex=codex,
        reports_root=settings.reports_path,
    )


def _run_polling_service(
    *,
    service: AssignmentNotifierService,
    scheduler: AnalysisScheduler | None,
    stop_event: threading.Event,
    once: bool,
) -> None:
    try:
        if once:
            service.poll_once()
        else:
            service.run_forever(stop_event)
    finally:
        # Analysis workers call jira.get_issue(). This helper is invoked inside
        # JiraClient's context, so wait before its shared HTTP client is closed.
        if scheduler is not None:
            scheduler.close()


def _print_status(repository: TicketRepository, issue_key: str) -> None:
    ticket = repository.get_ticket(issue_key)
    if ticket is None:
        raise SystemExit(f"jira-codex: no stored ticket found for {issue_key}")
    print(f"Ticket: {ticket.issue_key} — {ticket.summary}")
    analysis_status = ticket.analysis_status
    if analysis_status in {"running", "canceling"} and not process_is_running(
        ticket.analysis_pid
    ):
        analysis_status += " (stale process; run jira-codex --once to recover)"
    print(f"Analysis: {analysis_status}")
    if ticket.analysis_status in {"running", "canceling"}:
        print(
            "Analysis processes: "
            f"wrapper={ticket.analysis_pid or '-'}, codex={ticket.analysis_codex_pid or '-'}"
        )
    if ticket.branch_name:
        print(f"Branch: {ticket.branch_name}")
    if ticket.worktree_path:
        print(f"Worktree: {ticket.worktree_path}")
    if ticket.report_path:
        print(f"Plan: {ticket.report_path}")
        print(f"Analysis events: {Path(ticket.report_path).with_suffix('.jsonl')}")
    if ticket.codex_thread_id:
        print(f"Codex session: {ticket.codex_thread_id}")
    if ticket.analysis_error:
        print(f"Analysis error: {ticket.analysis_error}")
    implementation_status = ticket.implementation_status
    if implementation_status in {"running", "canceling"} and not process_is_running(
        ticket.implementation_pid
    ):
        implementation_status += " (stale process; approve again to recover)"
    print(f"Implementation: {implementation_status}")
    if ticket.implementation_status in {"running", "canceling"}:
        print(
            "Implementation processes: "
            f"wrapper={ticket.implementation_pid or '-'}, "
            f"codex={ticket.implementation_codex_pid or '-'}"
        )
    if ticket.implementation_report_path:
        print(f"Implementation report: {ticket.implementation_report_path}")
    if ticket.implementation_error:
        print(f"Implementation error: {ticket.implementation_error}")


def _show_logs(
    *,
    repository: TicketRepository,
    settings: Settings,
    issue_key: str,
    follow: bool,
    raw: bool,
    implementation: bool,
) -> None:
    ticket = repository.get_ticket(issue_key)
    if ticket is None:
        raise SystemExit(f"jira-codex: no stored ticket found for {issue_key}")
    report_path = _saved_or_expected_report(ticket, settings, implementation=implementation)
    events_path = report_path.with_suffix(".jsonl")
    print(f"Codex events: {events_path}")
    if follow:
        print("Following events; press Ctrl-C to stop.\n")

    position = 0
    try:
        while True:
            if events_path.is_file():
                size = events_path.stat().st_size
                if size < position:
                    position = 0
                with events_path.open(encoding="utf-8") as events_file:
                    events_file.seek(position)
                    for line in events_file:
                        if raw:
                            print(line, end="")
                            continue
                        event = decode_codex_event(line)
                        if event is None:
                            continue
                        message = format_codex_event(event)
                        if message is not None:
                            print(message, flush=True)
                    position = events_file.tell()

            ticket = repository.get_ticket(issue_key)
            assert ticket is not None
            status = ticket.implementation_status if implementation else ticket.analysis_status
            pid = ticket.implementation_pid if implementation else ticket.analysis_pid
            if status in {"running", "canceling"} and not process_is_running(pid):
                status = "stale"
            if not follow or status not in {"pending", "running", "canceling"}:
                if not events_path.exists():
                    print(f"No event log exists yet; current status is {status}.")
                break
            time.sleep(0.5)
    except KeyboardInterrupt:
        print("\nStopped following logs.")


def _print_jobs(repository: TicketRepository, *, issue_key: str | None = None) -> None:
    if issue_key is not None:
        validate_issue_key(issue_key)
    rows = _active_job_rows(repository)
    if issue_key is not None:
        rows = [row for row in rows if row[0].issue_key == issue_key]
    if not rows:
        if issue_key is None:
            print("No managed Codex jobs are running.")
        else:
            print(f"No managed Codex job is running for {issue_key}.")
        return

    headers = (
        "TICKET",
        "PHASE",
        "STATUS",
        "SESSION_ID",
        "CODEX_PID",
        "WRAPPER_PID",
        "ELAPSED",
        "PROCESS",
    )
    values = [
        (
            ticket.issue_key,
            phase,
            status,
            ticket.codex_thread_id or "-",
            str(codex_pid or "-"),
            str(wrapper_pid or "-"),
            _format_elapsed(started_at),
            _job_process_state(codex_pid, wrapper_pid),
        )
        for ticket, phase, status, codex_pid, wrapper_pid, started_at in rows
    ]
    widths = [
        max(len(headers[index]), *(len(row[index]) for row in values))
        for index in range(len(headers))
    ]
    print("  ".join(value.ljust(widths[index]) for index, value in enumerate(headers)))
    for row in values:
        print("  ".join(value.ljust(widths[index]) for index, value in enumerate(row)))

    print("\nFollow live output:")
    for ticket, phase, *_rest in rows:
        implementation_flag = " --implementation" if phase == "implementation" else ""
        print(f"  jira-codex logs {ticket.issue_key}{implementation_flag} --follow")
    print("Use --raw to show the original Codex JSONL events.")


def _kill_jobs(
    repository: TicketRepository,
    *,
    issue_key: str | None,
    kill_all: bool,
    force: bool,
) -> None:
    if kill_all == (issue_key is not None):
        raise ValueError("provide exactly one ticket key or --all")
    if issue_key is not None:
        validate_issue_key(issue_key)

    rows = _active_job_rows(repository)
    if issue_key is not None:
        rows = [row for row in rows if row[0].issue_key == issue_key]
    if not rows:
        target = "any ticket" if kill_all else issue_key
        print(f"No managed Codex job is running for {target}.")
        return

    canceled = 0
    for ticket, phase, _status, codex_pid, _wrapper_pid, _started_at in rows:
        if codex_pid is None:
            print(f"Skipped {ticket.issue_key} {phase}: Codex is still starting.")
            continue
        if not is_codex_exec_process_group(codex_pid):
            print(f"Skipped {ticket.issue_key} {phase}: Codex PID {codex_pid} is stale.")
            continue
        repository.mark_codex_canceling(ticket.issue_key, phase)
        terminate_codex_process_group(codex_pid, force=force)
        action = "Force-killed" if force else "Cancellation requested for"
        print(f"{action} {ticket.issue_key} {phase} (Codex process group {codex_pid}).")
        canceled += 1
    if canceled == 0:
        print("No live managed Codex process groups were signaled.")


def _active_job_rows(
    repository: TicketRepository,
) -> list[tuple[Ticket, str, str, int | None, int | None, datetime | None]]:
    rows: list[tuple[Ticket, str, str, int | None, int | None, datetime | None]] = []
    for ticket in repository.active_codex_jobs():
        if ticket.analysis_status in {"running", "canceling"}:
            rows.append(
                (
                    ticket,
                    "analysis",
                    ticket.analysis_status,
                    ticket.analysis_codex_pid,
                    ticket.analysis_pid,
                    ticket.analysis_started_at,
                )
            )
        if ticket.implementation_status in {"running", "canceling"}:
            rows.append(
                (
                    ticket,
                    "implementation",
                    ticket.implementation_status,
                    ticket.implementation_codex_pid,
                    ticket.implementation_pid,
                    ticket.implementation_started_at,
                )
            )
    return rows


def _job_process_state(codex_pid: int | None, wrapper_pid: int | None) -> str:
    if codex_pid is not None:
        return "alive" if is_codex_exec_process_group(codex_pid) else "stale"
    return "starting" if process_is_running(wrapper_pid) else "stale"


def _format_elapsed(started_at: datetime | None) -> str:
    if started_at is None:
        return "-"
    now = datetime.now(UTC).replace(tzinfo=None)
    seconds = max(0, int((now - started_at).total_seconds()))
    hours, remainder = divmod(seconds, 3600)
    minutes, seconds = divmod(remainder, 60)
    return f"{hours:02d}:{minutes:02d}:{seconds:02d}"


def _saved_or_expected_report(
    ticket: Ticket,
    settings: Settings,
    *,
    implementation: bool,
) -> Path:
    saved = ticket.implementation_report_path if implementation else ticket.report_path
    if saved:
        return Path(saved)
    repository_name = settings.require_repository_path().name
    filename = "implementation.md" if implementation else "analysis.md"
    return settings.reports_path / repository_name / ticket.issue_key / filename


if __name__ == "__main__":
    main()
