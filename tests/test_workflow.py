from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

import jira_notifier.database as database_module
from jira_notifier.database import TicketRepository
from jira_notifier.domain import JiraIssueDetails
from jira_notifier.workflow import (
    AnalysisManager,
    CodexResult,
    CodexRunner,
    GitWorktreeManager,
    WorkflowError,
    Worktree,
    validate_issue_key,
)


def git(path: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", "-C", str(path), *args],
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def make_repository(path: Path) -> None:
    path.mkdir()
    git(path, "init", "-b", "main")
    git(path, "config", "user.name", "Test User")
    git(path, "config", "user.email", "test@example.invalid")
    (path / "README.md").write_text("test\n", encoding="utf-8")
    git(path, "add", "README.md")
    git(path, "commit", "-m", "Initial commit")


def details(key: str = "KAN-3") -> JiraIssueDetails:
    return JiraIssueDetails(
        issue_id="10003",
        key=key,
        summary="Implement feature",
        description_markdown="Detailed requirements",
        status="To Do",
        issue_type="Task",
        priority="Medium",
        assignee_account_id="me",
        labels=("backend",),
        updated_at="2026-07-19T00:00:00.000+0000",
    )


def test_worktree_uses_exact_ticket_branch_and_is_reused(tmp_path: Path) -> None:
    repository = tmp_path / "project"
    make_repository(repository)
    source_env = repository / ".env"
    source_env.write_text("PROJECT_SETTING=original\n", encoding="utf-8")
    manager = GitWorktreeManager(
        repository_path=repository,
        worktrees_root=tmp_path / "worktrees",
        default_branch="main",
    )

    first = manager.prepare("KAN-3")
    assert (first.path / ".env").read_text(encoding="utf-8") == "PROJECT_SETTING=original\n"

    (first.path / ".env").write_text("PROJECT_SETTING=worktree\n", encoding="utf-8")
    source_env.write_text("PROJECT_SETTING=updated\n", encoding="utf-8")
    second = manager.prepare("KAN-3")

    assert first == second
    assert first.branch_name == "KAN-3"
    assert git(first.path, "branch", "--show-current") == "KAN-3"
    assert first.path == tmp_path / "worktrees" / "project" / "KAN-3"
    assert (first.path / ".env").read_text(encoding="utf-8") == "PROJECT_SETTING=worktree\n"


def test_worktree_creation_succeeds_without_source_environment_file(tmp_path: Path) -> None:
    repository = tmp_path / "project"
    make_repository(repository)
    manager = GitWorktreeManager(
        repository_path=repository,
        worktrees_root=tmp_path / "worktrees",
        default_branch="main",
    )

    worktree = manager.prepare("KAN-3")

    assert not (worktree.path / ".env").exists()


def test_missing_registered_worktree_is_recreated(tmp_path: Path) -> None:
    repository = tmp_path / "project"
    make_repository(repository)
    (repository / ".env").write_text("PROJECT_SETTING=recreated\n", encoding="utf-8")
    manager = GitWorktreeManager(
        repository_path=repository,
        worktrees_root=tmp_path / "worktrees",
        default_branch="main",
    )
    first = manager.prepare("KAN-3")
    shutil.rmtree(first.path)

    recreated = manager.prepare("KAN-3")

    assert recreated == first
    assert recreated.path.is_dir()
    assert git(recreated.path, "branch", "--show-current") == "KAN-3"
    assert (recreated.path / ".env").read_text(encoding="utf-8") == (
        "PROJECT_SETTING=recreated\n"
    )


@pytest.mark.parametrize("key", ["kan-3", "KAN 3", "../KAN-3", "KAN-3-extra"])
def test_issue_key_validation_rejects_unsafe_branch_names(key: str) -> None:
    with pytest.raises(WorkflowError):
        validate_issue_key(key)


class FakeWorktrees:
    def __init__(self, path: Path) -> None:
        self.repository_path = path
        self.path = path / "worktree"
        self.path.mkdir(parents=True)
        self.verified: list[tuple[str, Path]] = []

    def prepare(self, issue_key: str) -> Worktree:
        return Worktree(branch_name=issue_key, path=self.path)

    def verify(self, issue_key: str, path: Path) -> None:
        self.verified.append((issue_key, path))


class FakeCodex:
    def __init__(self) -> None:
        self.approved_thread: str | None = None

    def analyze(
        self,
        *,
        worktree: Path,
        prompt: str,
        report_path: Path,
        on_thread_started: object = None,
        on_process_started: object = None,
    ) -> CodexResult:
        assert worktree.is_dir()
        assert "KAN-3" in prompt
        if callable(on_process_started):
            on_process_started(12345)
        if callable(on_thread_started):
            on_thread_started("thread-for-kan-3")
        report_path.parent.mkdir(parents=True)
        report_path.write_text("# Approved plan\n", encoding="utf-8")
        return CodexResult(
            thread_id="thread-for-kan-3",
            report_path=report_path,
            events_path=report_path.with_suffix(".jsonl"),
        )

    def approve(
        self,
        *,
        worktree: Path,
        thread_id: str,
        prompt: str,
        report_path: Path,
        on_process_started: object = None,
    ) -> CodexResult:
        assert worktree.is_dir()
        if callable(on_process_started):
            on_process_started(23456)
        self.approved_thread = thread_id
        assert "Approved plan" not in prompt
        report_path.write_text("Implemented and tested\n", encoding="utf-8")
        return CodexResult(
            thread_id=thread_id,
            report_path=report_path,
            events_path=report_path.with_suffix(".jsonl"),
        )


def test_approval_resumes_saved_thread_and_worktree(
    tmp_path: Path,
    repository: TicketRepository,
) -> None:
    worktrees = FakeWorktrees(tmp_path / "project")
    codex = FakeCodex()
    manager = AnalysisManager(
        repository=repository,
        get_issue=lambda _key: details(),
        worktrees=worktrees,  # type: ignore[arg-type]
        codex=codex,  # type: ignore[arg-type]
        reports_root=tmp_path / "reports",
    )

    analysis = manager.request_and_run("KAN-3")
    implementation = manager.approve("KAN-3")

    assert analysis.read_text(encoding="utf-8") == "# Approved plan\n"
    assert implementation.read_text(encoding="utf-8") == "Implemented and tested\n"
    assert codex.approved_thread == "thread-for-kan-3"
    assert worktrees.verified == [("KAN-3", worktrees.path)]
    ticket = repository.get_ticket("KAN-3")
    assert ticket is not None
    assert ticket.analysis_status == "completed"
    assert ticket.implementation_status == "completed"


def test_codex_runner_streams_jsonl_and_records_thread(tmp_path: Path) -> None:
    fake_codex = tmp_path / "fake-codex"
    fake_codex.write_text(
        """#!/usr/bin/env python3
import json
import pathlib
import sys

report = pathlib.Path(sys.argv[sys.argv.index("--output-last-message") + 1])
print(json.dumps({"type": "thread.started", "thread_id": "thread-live"}), flush=True)
print(json.dumps({"type": "turn.started"}), flush=True)
report.write_text(str(pathlib.Path.cwd()), encoding="utf-8")
print(
    json.dumps(
        {"type": "turn.completed", "usage": {"input_tokens": 5, "output_tokens": 2}}
    ),
    flush=True,
)
""",
        encoding="utf-8",
    )
    fake_codex.chmod(0o755)
    report = tmp_path / "output" / "analysis.md"
    threads: list[str] = []
    processes: list[int] = []
    live_snapshots: list[str] = []
    runner = CodexRunner(command=str(fake_codex), timeout_seconds=60)

    def thread_started(thread_id: str) -> None:
        threads.append(thread_id)
        live_snapshots.append(report.with_suffix(".jsonl").read_text(encoding="utf-8"))

    result = runner.analyze(
        worktree=tmp_path,
        prompt="Analyze",
        report_path=report,
        on_thread_started=thread_started,
        on_process_started=processes.append,
    )

    assert result.thread_id == "thread-live"
    assert threads == ["thread-live"]
    assert len(processes) == 1
    assert processes[0] > 0
    assert '"type": "thread.started"' in live_snapshots[0]
    assert report.read_text(encoding="utf-8") == str(tmp_path)
    assert '"type": "turn.started"' in result.events_path.read_text(encoding="utf-8")

    resume_worktree = tmp_path / "resume-worktree"
    resume_worktree.mkdir()
    resumed_report = tmp_path / "output" / "implementation.md"
    runner.approve(
        worktree=resume_worktree,
        thread_id="thread-live",
        prompt="Implement",
        report_path=resumed_report,
    )
    assert resumed_report.read_text(encoding="utf-8") == str(resume_worktree)


def test_interrupted_implementation_is_recoverable(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
    repository: TicketRepository,
) -> None:
    repository.ensure_ticket(details())
    monkeypatch.setattr(database_module.os, "getpid", lambda: 999_999_999)
    repository.mark_implementation_running(
        "KAN-3",
        report_path=str(tmp_path / "implementation.md"),
    )

    assert repository.recover_interrupted_implementations() == 1
    ticket = repository.get_ticket("KAN-3")
    assert ticket is not None
    assert ticket.implementation_status == "failed"
    assert "approve again" in str(ticket.implementation_error)
