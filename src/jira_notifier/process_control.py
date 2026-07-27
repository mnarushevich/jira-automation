from __future__ import annotations

import os
import shlex
import signal
import subprocess
from pathlib import Path


class ProcessControlError(RuntimeError):
    pass


def is_codex_exec_process_group(pid: int | None) -> bool:
    """Return whether PID is a live, isolated `codex exec` process-group leader."""
    if pid is None or pid <= 0:
        return False
    try:
        if os.getpgid(pid) != pid:
            return False
    except (ProcessLookupError, PermissionError):
        return False

    result = subprocess.run(
        ["ps", "-p", str(pid), "-o", "command="],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        return False
    try:
        arguments = shlex.split(result.stdout.strip())
    except ValueError:
        return False
    return any(
        Path(argument).name == "codex"
        and index + 1 < len(arguments)
        and arguments[index + 1] == "exec"
        for index, argument in enumerate(arguments)
    )


def terminate_codex_process_group(pid: int, *, force: bool = False) -> None:
    """Signal only a verified process group created for a managed Codex execution."""
    if not is_codex_exec_process_group(pid):
        raise ProcessControlError(
            f"PID {pid} is not a live managed codex exec process-group leader"
        )
    try:
        os.killpg(pid, signal.SIGKILL if force else signal.SIGTERM)
    except ProcessLookupError as error:
        raise ProcessControlError(f"Codex process group {pid} already stopped") from error
