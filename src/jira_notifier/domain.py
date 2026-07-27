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


@dataclass(frozen=True, slots=True)
class JiraIssueDetails:
    issue_id: str
    key: str
    summary: str
    description_markdown: str
    status: str
    issue_type: str
    priority: str
    assignee_account_id: str | None
    labels: tuple[str, ...]
    updated_at: str | None
