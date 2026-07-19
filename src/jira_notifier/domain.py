from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True, slots=True)
class JiraIssue:
    issue_id: str
    key: str
    summary: str
    status: str
    assignee_account_id: str | None
    updated_at: str | None
