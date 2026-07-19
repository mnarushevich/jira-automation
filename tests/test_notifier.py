from __future__ import annotations

from pathlib import Path

import pytest

from jira_notifier import notifier as notifier_module
from jira_notifier.notifier import MacOSNotifier, PopupMessage


def test_macos_notifier_sends_ticket_to_running_popup_manager(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    sent: list[PopupMessage] = []
    notifier = MacOSNotifier(tmp_path / "popup.sock")
    monkeypatch.setattr(notifier_module.sys, "platform", "darwin")
    monkeypatch.setattr(notifier, "_send", sent.append)

    notifier.notify_assignment(
        issue_key="OPS-42",
        summary='Summary with "quotes" and Unicode: café',
        issue_url="https://example.atlassian.net/browse/OPS-42",
    )

    assert sent == [
        PopupMessage(
            issue_key="OPS-42",
            summary='Summary with "quotes" and Unicode: café',
            issue_url="https://example.atlassian.net/browse/OPS-42",
        )
    ]


def test_macos_notifier_starts_manager_when_socket_is_unavailable(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    attempts = 0
    starts = 0
    notifier = MacOSNotifier(tmp_path / "popup.sock")

    def fake_send(_message: PopupMessage) -> None:
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            raise FileNotFoundError

    def fake_start() -> None:
        nonlocal starts
        starts += 1

    monkeypatch.setattr(notifier_module.sys, "platform", "darwin")
    monkeypatch.setattr(notifier, "_send", fake_send)
    monkeypatch.setattr(notifier, "_start_manager", fake_start)

    notifier.notify_assignment(
        issue_key="OPS-43",
        summary="Another ticket",
        issue_url="https://example.atlassian.net/browse/OPS-43",
    )

    assert attempts == 2
    assert starts == 1


def test_macos_notifier_rejects_other_platforms(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(notifier_module.sys, "platform", "linux")

    with pytest.raises(RuntimeError, match="only be sent on macOS"):
        MacOSNotifier().notify_assignment(
            issue_key="OPS-42",
            summary="Summary",
            issue_url="https://example.atlassian.net/browse/OPS-42",
        )
