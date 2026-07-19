from __future__ import annotations

import httpx

from jira_notifier.jira import JiraClient


def test_search_uses_enhanced_search_pagination() -> None:
    requests: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        requests.append(request)
        body = request.read().decode()
        if '"nextPageToken":"next-token"' in body:
            return httpx.Response(
                200,
                json={
                    "isLast": True,
                    "issues": [
                        {
                            "id": "10002",
                            "key": "OPS-2",
                            "fields": {
                                "summary": "Second",
                                "status": {"name": "Open"},
                                "assignee": {"accountId": "me"},
                                "updated": "2026-07-19T01:00:00.000+0000",
                            },
                        }
                    ],
                },
            )
        return httpx.Response(
            200,
            json={
                "nextPageToken": "next-token",
                "issues": [
                    {
                        "id": "10001",
                        "key": "OPS-1",
                        "fields": {
                            "summary": "First",
                            "status": {"name": "To Do"},
                            "assignee": {"accountId": "me"},
                            "updated": "2026-07-19T00:00:00.000+0000",
                        },
                    }
                ],
            },
        )

    http_client = httpx.Client(
        base_url="https://example.atlassian.net",
        transport=httpx.MockTransport(handler),
    )
    client = JiraClient(
        base_url="https://example.atlassian.net",
        email="me@example.com",
        api_token="token",
        timeout_seconds=10,
        page_size=100,
        http_client=http_client,
    )

    issues = client.search_assigned_issues("assignee = currentUser()")

    assert [issue.key for issue in issues] == ["OPS-1", "OPS-2"]
    assert all(request.url.path == "/rest/api/3/search/jql" for request in requests)
    assert len(requests) == 2
