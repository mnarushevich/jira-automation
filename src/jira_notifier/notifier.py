from __future__ import annotations

import hashlib
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Protocol


class Notifier(Protocol):
    def notify_assignment(self, *, issue_key: str, summary: str, issue_url: str) -> None: ...


@dataclass(frozen=True, slots=True)
class PopupMessage:
    issue_key: str
    summary: str
    issue_url: str


class MacOSNotifier:
    """Sends tickets to a local manager that displays persistent stacked popup cards."""

    def __init__(self, socket_path: Path | None = None) -> None:
        self._socket_path = socket_path or popup_socket_path()

    def notify_assignment(self, *, issue_key: str, summary: str, issue_url: str) -> None:
        if sys.platform != "darwin":
            raise RuntimeError("macOS notifications can only be sent on macOS")

        message = PopupMessage(issue_key=issue_key, summary=summary, issue_url=issue_url)
        try:
            self._send(message)
            return
        except OSError:
            self._start_manager()

        deadline = time.monotonic() + 3
        last_error: OSError | None = None
        while time.monotonic() < deadline:
            try:
                self._send(message)
                return
            except OSError as error:
                last_error = error
                time.sleep(0.05)

        raise RuntimeError("The macOS popup manager did not start") from last_error

    def _send(self, message: PopupMessage) -> None:
        payload = json.dumps(asdict(message), ensure_ascii=False).encode("utf-8") + b"\n"
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(1)
            client.connect(str(self._socket_path))
            client.sendall(payload)
            response = client.recv(16)
        if response != b"OK":
            raise OSError("The popup manager rejected the notification")

    def _start_manager(self) -> None:
        manager_binary = self._manager_binary()
        log_path = manager_binary.with_suffix(".log")
        log_file = log_path.open("a", encoding="utf-8")
        subprocess.Popen(
            [
                str(manager_binary),
                "--socket",
                str(self._socket_path),
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=log_file,
            close_fds=True,
            start_new_session=True,
        )
        log_file.close()

    def _manager_binary(self) -> Path:
        source = Path(__file__).with_name("JiraPopupManager.m")
        source_digest = hashlib.sha256(source.read_bytes()).hexdigest()[:12]
        binary = Path(tempfile.gettempdir()) / f"jira-popup-manager-{source_digest}"
        if binary.is_file() and os.access(binary, os.X_OK):
            return binary

        module_cache = Path(tempfile.gettempdir()) / "jira-notifier-clang-cache"
        module_cache.mkdir(exist_ok=True)
        try:
            subprocess.run(
                [
                    "/usr/bin/clang",
                    "-fobjc-arc",
                    "-fblocks",
                    str(source),
                    "-o",
                    str(binary),
                    "-framework",
                    "Cocoa",
                ],
                check=True,
                capture_output=True,
                text=True,
                timeout=60,
                env={**os.environ, "CLANG_MODULE_CACHE_PATH": str(module_cache)},
            )
        except subprocess.CalledProcessError as error:
            details = error.stderr.strip() or error.stdout.strip()
            raise RuntimeError(f"Could not build the macOS popup manager: {details}") from error
        return binary


def popup_socket_path() -> Path:
    return Path(tempfile.gettempdir()) / f"jira-assignment-notifier-{os.getuid()}.sock"
