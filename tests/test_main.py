from __future__ import annotations

from pathlib import Path

import pytest

import jira_notifier.main as main_module
from jira_notifier.database import TicketRepository
from jira_notifier.domain import JiraIssueDetails


def details(key: str) -> JiraIssueDetails:
    return JiraIssueDetails(
        issue_id=f"id-{key}",
        key=key,
        summary="Managed Codex job",
        description_markdown="Test",
        status="To Do",
        issue_type="Task",
        priority="Medium",
        assignee_account_id="me",
        labels=(),
        updated_at="2026-07-19T00:00:00.000+0000",
    )


def running_analysis(repository: TicketRepository, key: str, codex_pid: int) -> None:
    repository.ensure_ticket(details(key))
    repository.request_analysis(key)
    assert repository.claim_analysis(key)
    repository.mark_analysis_prepared(
        key,
        branch_name=key,
        worktree_path=str(Path("/tmp") / key),
        report_path=str(Path("/tmp") / key / "analysis.md"),
    )
    repository.mark_analysis_codex_started(key, codex_pid)


def test_jobs_lists_one_logical_managed_job(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    repository: TicketRepository,
) -> None:
    running_analysis(repository, "KAN-3", 1234)
    monkeypatch.setattr(main_module, "is_codex_exec_process_group", lambda pid: pid == 1234)

    main_module._print_jobs(repository)

    output = capsys.readouterr().out
    assert "KAN-3" in output
    assert "analysis" in output
    assert "1234" in output
    assert "alive" in output
    assert "SESSION_ID" in output
    assert "jira-codex logs KAN-3 --follow" in output


def test_jobs_filters_by_ticket_and_shows_codex_session(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    repository: TicketRepository,
) -> None:
    running_analysis(repository, "KAN-3", 1234)
    running_analysis(repository, "KAN-4", 5678)
    repository.mark_analysis_thread_started("KAN-4", "thread-for-kan-4")
    monkeypatch.setattr(main_module, "is_codex_exec_process_group", lambda pid: True)

    main_module._print_jobs(repository, issue_key="KAN-4")

    output = capsys.readouterr().out
    assert "KAN-3" not in output
    assert "KAN-4" in output
    assert "thread-for-kan-4" in output
    assert "jira-codex logs KAN-4 --follow" in output


def test_jobs_reports_when_ticket_has_no_active_job(
    capsys: pytest.CaptureFixture[str],
    repository: TicketRepository,
) -> None:
    main_module._print_jobs(repository, issue_key="KAN-4")

    assert capsys.readouterr().out == "No managed Codex job is running for KAN-4.\n"


def test_kill_one_marks_job_canceling_and_signals_group(
    monkeypatch: pytest.MonkeyPatch,
    repository: TicketRepository,
) -> None:
    running_analysis(repository, "KAN-3", 1234)
    signals: list[tuple[int, bool]] = []
    monkeypatch.setattr(main_module, "is_codex_exec_process_group", lambda pid: True)
    monkeypatch.setattr(
        main_module,
        "terminate_codex_process_group",
        lambda pid, force=False: signals.append((pid, force)),
    )

    main_module._kill_jobs(repository, issue_key="KAN-3", kill_all=False, force=False)

    ticket = repository.get_ticket("KAN-3")
    assert ticket is not None
    assert ticket.analysis_status == "canceling"
    assert signals == [(1234, False)]

    repository.mark_analysis_failed("KAN-3", "Codex exited with status -15")
    ticket = repository.get_ticket("KAN-3")
    assert ticket is not None
    assert ticket.analysis_status == "canceled"
    assert ticket.analysis_error == "Canceled by user"


def test_kill_all_signals_every_managed_job(
    monkeypatch: pytest.MonkeyPatch,
    repository: TicketRepository,
) -> None:
    running_analysis(repository, "KAN-3", 1234)
    running_analysis(repository, "KAN-4", 5678)
    signals: list[int] = []
    monkeypatch.setattr(main_module, "is_codex_exec_process_group", lambda pid: True)
    monkeypatch.setattr(
        main_module,
        "terminate_codex_process_group",
        lambda pid, force=False: signals.append(pid),
    )

    main_module._kill_jobs(repository, issue_key=None, kill_all=True, force=True)

    assert signals == [1234, 5678]
