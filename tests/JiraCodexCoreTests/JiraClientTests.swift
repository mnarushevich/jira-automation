import Foundation
import Testing
@testable import JiraCodexCore

@Suite("Jira API", .serialized)
struct JiraClientTests {
    @Test func searchParsesStatusCategoryAndPaginates() async throws {
        defer { URLProtocolStub.handler = nil }
        let lock = NSLock()
        var requestCount = 0
        URLProtocolStub.handler = { request in
            lock.lock()
            defer { lock.unlock() }
            requestCount += 1
            let page = requestCount
            let payload: [String: Any] = [
                "issues": [
                    [
                        "id": "\(page)",
                        "key": "PROJ-\(page)",
                        "fields": [
                            "summary": "Ticket \(page)",
                            "status": [
                                "name": "To Do",
                                "statusCategory": ["key": "new"],
                            ],
                            "assignee": ["accountId": "me"],
                            "updated": "v\(page)",
                        ],
                    ],
                ],
                "isLast": page == 2,
                "nextPageToken": page == 1 ? "next" : NSNull(),
            ]
            return (200, try JSONSerialization.data(withJSONObject: payload))
        }
        let client = try makeClient()

        let issues = try await client.searchAssignedIssues(jql: "assignee = currentUser()")

        #expect(issues.map(\.key) == ["PROJ-1", "PROJ-2"])
        #expect(issues.first?.statusCategory == "new")
        #expect(requestCount == 2)
    }

    @Test func issueConvertsADFDescription() async throws {
        defer { URLProtocolStub.handler = nil }
        URLProtocolStub.handler = { _ in
            let payload: [String: Any] = [
                "id": "11",
                "key": "PROJ-11",
                "fields": [
                    "summary": "Native app",
                    "description": [
                        "type": "doc",
                        "content": [
                            [
                                "type": "paragraph",
                                "content": [["type": "text", "text": "Build it"]],
                            ],
                        ],
                    ],
                    "status": [
                        "name": "In Progress",
                        "statusCategory": ["key": "indeterminate"],
                    ],
                    "issuetype": ["name": "Story"],
                    "priority": ["name": "High"],
                    "assignee": ["accountId": "me"],
                    "labels": ["swift"],
                    "updated": "v2",
                    "comment": [
                        "comments": [
                            [
                                "author": ["displayName": "Product Owner"],
                                "created": "2026-01-01",
                                "body": [
                                    "type": "doc",
                                    "content": [
                                        [
                                            "type": "paragraph",
                                            "content": [["type": "text", "text": "Default on"]],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                    "attachment": [
                        [
                            "filename": "design.png",
                            "mimeType": "image/png",
                            "size": 123,
                            "content": "https://example.atlassian.net/attachment/1",
                        ],
                    ],
                    "parent": ["key": "PROJ-1"],
                    "subtasks": [["key": "PROJ-12"]],
                ],
            ]
            return (200, try JSONSerialization.data(withJSONObject: payload))
        }
        let client = try makeClient()

        let issue = try await client.issue(key: "PROJ-11")

        #expect(issue.descriptionMarkdown == "Build it")
        #expect(issue.statusCategory == "indeterminate")
        #expect(issue.labels == ["swift"])
        #expect(issue.comments.first?.bodyMarkdown == "Default on")
        #expect(issue.attachments.first?.filename == "design.png")
        #expect(issue.parentKey == "PROJ-1")
        #expect(issue.subtaskKeys == ["PROJ-12"])
    }

    @Test func unauthorizedResponseProducesUsefulError() async throws {
        defer { URLProtocolStub.handler = nil }
        URLProtocolStub.handler = { _ in
            let payload = ["errorMessages": ["Unauthorized"]]
            return (401, try JSONSerialization.data(withJSONObject: payload))
        }
        let client = try makeClient()

        do {
            _ = try await client.currentUser()
            Issue.record("Expected an authentication error")
        } catch {
            #expect(error.localizedDescription.contains("credentials"))
        }
    }

    private func makeClient() throws -> JiraClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        return try JiraClient(
            baseURL: URL(string: "https://example.atlassian.net")!,
            email: "me@example.com",
            apiToken: "secret",
            session: URLSession(configuration: configuration)
        )
    }
}

private final class URLProtocolStub: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
