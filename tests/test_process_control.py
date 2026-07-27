from __future__ import annotations

import signal
import subprocess
from types import SimpleNamespace

import pytest

import jira_notifier.process_control as process_control
from jira_notifier.process_control import ProcessControlError


def test_codex_exec_process_group_is_verified(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(process_control.os, "getpgid", lambda pid: pid)
    monkeypatch.setattr(
        process_control.subprocess,
        "run",
        lambda *args, **kwargs: SimpleNamespace(
            returncode=0,
            stdout="node /opt/codex/bin/codex exec resume --json thread-id",
        ),
    )

    assert process_control.is_codex_exec_process_group(1234)


def test_non_codex_process_is_not_verified(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(process_control.os, "getpgid", lambda pid: pid)
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda *args, **kwargs: SimpleNamespace(returncode=0, stdout="python worker.py"),
    )

    assert not process_control.is_codex_exec_process_group(1234)


def test_terminate_signals_only_verified_group(monkeypatch: pytest.MonkeyPatch) -> None:
    signals: list[tuple[int, signal.Signals]] = []
    monkeypatch.setattr(process_control, "is_codex_exec_process_group", lambda pid: True)
    monkeypatch.setattr(process_control.os, "killpg", lambda pid, sig: signals.append((pid, sig)))

    process_control.terminate_codex_process_group(1234)
    process_control.terminate_codex_process_group(5678, force=True)

    assert signals == [(1234, signal.SIGTERM), (5678, signal.SIGKILL)]


def test_terminate_rejects_unverified_group(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(process_control, "is_codex_exec_process_group", lambda pid: False)

    with pytest.raises(ProcessControlError):
        process_control.terminate_codex_process_group(1234)
