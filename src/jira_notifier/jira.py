from __future__ import annotations

from collections.abc import Iterator
from typing import Any

import httpx

from jira_notifier.adf import adf_to_markdown
from jira_notifier.domain import JiraIssue, JiraIssueDetails


class JiraClient:
    """Minimal Jira Cloud client for enhanced JQL issue search."""

    SEARCH_PATH = "/rest/api/3/search/jql"
    FIELDS = ["summary", "status", "assignee", "updated"]
    DETAIL_FIELDS = [
        "summary",
        "description",
        "status",
        "issuetype",
        "priority",
        "assignee",
        "labels",
        "updated",
    ]

    def __init__(
        self,
        *,
        base_url: str,
        email: str,
        api_token: str,
        timeout_seconds: float,
        page_size: int,
        http_client: httpx.Client | None = None,
    ) -> None:
        self._page_size = page_size
        self._owns_client = http_client is None
        self._client = http_client or httpx.Client(
            base_url=base_url,
            auth=httpx.BasicAuth(email, api_token),
            headers={"Accept": "application/json", "Content-Type": "application/json"},
            timeout=timeout_seconds,
        )

    def close(self) -> None:
        if self._owns_client:
            self._client.close()

    def __enter__(self) -> JiraClient:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def search_assigned_issues(self, jql: str) -> list[JiraIssue]:
        issues: list[JiraIssue] = []
        seen_tokens: set[str] = set()
        next_page_token: str | None = None

        while True:
            body: dict[str, Any] = {
                "jql": jql,
                "fields": self.FIELDS,
                "maxResults": self._page_size,
            }
            if next_page_token:
                body["nextPageToken"] = next_page_token

            response = self._client.post(self.SEARCH_PATH, json=body)
            response.raise_for_status()
            payload = response.json()
            if not isinstance(payload, dict):
                raise ValueError("Jira search returned a non-object response")

            raw_issues = payload.get("issues", [])
            if not isinstance(raw_issues, list):
                raise ValueError("Jira search response has an invalid issues field")
            issues.extend(self._parse_issue(raw) for raw in raw_issues)

            token = payload.get("nextPageToken")
            if payload.get("isLast") is True or not token:
                break
            if not isinstance(token, str):
                raise ValueError("Jira search response has an invalid nextPageToken")
            if token in seen_tokens:
                raise ValueError("Jira search returned a repeated nextPageToken")
            seen_tokens.add(token)
            next_page_token = token

        return issues

    def get_issue(self, issue_key: str) -> JiraIssueDetails:
        response = self._client.get(
            f"/rest/api/3/issue/{issue_key}",
            params={"fields": ",".join(self.DETAIL_FIELDS)},
        )
        response.raise_for_status()
        payload = response.json()
        if not isinstance(payload, dict):
            raise ValueError("Jira get issue returned a non-object response")
        fields = payload.get("fields")
        if not isinstance(fields, dict):
            raise ValueError("Jira issue detail response is missing fields")

        def named(field: str, fallback: str) -> str:
            value = fields.get(field)
            if isinstance(value, dict) and isinstance(value.get("name"), str):
                return value["name"]
            return fallback

        assignee = fields.get("assignee")
        labels = fields.get("labels")
        return JiraIssueDetails(
            issue_id=str(payload.get("id", "")),
            key=str(payload.get("key", issue_key)),
            summary=(
                fields["summary"] if isinstance(fields.get("summary"), str) else "(No summary)"
            ),
            description_markdown=adf_to_markdown(fields.get("description")),
            status=named("status", "Unknown"),
            issue_type=named("issuetype", "Unknown"),
            priority=named("priority", "Unknown"),
            assignee_account_id=(assignee.get("accountId") if isinstance(assignee, dict) else None),
            labels=tuple(label for label in labels if isinstance(label, str))
            if isinstance(labels, list)
            else (),
            updated_at=fields.get("updated") if isinstance(fields.get("updated"), str) else None,
        )

    @staticmethod
    def _parse_issue(raw: object) -> JiraIssue:
        if not isinstance(raw, dict):
            raise ValueError("Jira search returned an invalid issue")

        issue_id = raw.get("id")
        key = raw.get("key")
        fields = raw.get("fields")
        if (
            not isinstance(issue_id, str)
            or not isinstance(key, str)
            or not isinstance(fields, dict)
        ):
            raise ValueError("Jira issue is missing id, key, or fields")

        status_data = fields.get("status") or {}
        assignee_data = fields.get("assignee") or {}
        summary = fields.get("summary")
        updated_at = fields.get("updated")

        return JiraIssue(
            issue_id=issue_id,
            key=key,
            summary=summary if isinstance(summary, str) else "(No summary)",
            status=(
                status_data.get("name", "Unknown") if isinstance(status_data, dict) else "Unknown"
            ),
            assignee_account_id=(
                assignee_data.get("accountId") if isinstance(assignee_data, dict) else None
            ),
            updated_at=updated_at if isinstance(updated_at, str) else None,
        )

    @staticmethod
    def issue_keys(issues: Iterator[JiraIssue]) -> set[str]:
        return {issue.key for issue in issues}
