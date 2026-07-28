import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol JiraAPI: Sendable {
    func currentUser() async throws -> JiraUser
    func searchAssignedIssues(jql: String) async throws -> [JiraIssueSummary]
    func issue(key: String) async throws -> JiraIssueDetails
}

public final class JiraClient: JiraAPI, @unchecked Sendable {
    private let baseURL: URL
    private let authorization: String
    private let session: URLSession
    private let pageSize: Int

    public init(
        baseURL: URL,
        email: String,
        apiToken: String,
        session: URLSession = .shared,
        pageSize: Int = 100
    ) throws {
        guard baseURL.scheme?.lowercased() == "https" else {
            throw JiraCodexError.invalidConfiguration("Jira must use an HTTPS URL.")
        }
        self.baseURL = baseURL
        self.session = session
        self.pageSize = min(max(pageSize, 1), 100)
        let credentials = Data("\(email):\(apiToken)".utf8).base64EncodedString()
        self.authorization = "Basic \(credentials)"
    }

    public func currentUser() async throws -> JiraUser {
        let payload = try await request(path: "/rest/api/3/myself", method: "GET")
        guard
            let accountID = payload["accountId"] as? String,
            let displayName = payload["displayName"] as? String
        else {
            throw JiraCodexError.jira("Jira returned an invalid current-user response.")
        }
        return JiraUser(accountID: accountID, displayName: displayName)
    }

    public func searchAssignedIssues(jql: String) async throws -> [JiraIssueSummary] {
        var results: [JiraIssueSummary] = []
        var nextPageToken: String?
        var seenTokens = Set<String>()

        repeat {
            var body: [String: Any] = [
                "jql": jql,
                "fields": ["summary", "status", "assignee", "updated"],
                "maxResults": pageSize,
            ]
            if let nextPageToken {
                body["nextPageToken"] = nextPageToken
            }
            let payload = try await request(
                path: "/rest/api/3/search/jql",
                method: "POST",
                body: body
            )
            guard let issues = payload["issues"] as? [[String: Any]] else {
                throw JiraCodexError.jira("Jira search returned an invalid issues field.")
            }
            results.append(contentsOf: try issues.map(Self.parseSummary))

            if payload["isLast"] as? Bool == true {
                nextPageToken = nil
            } else if let token = payload["nextPageToken"] as? String, !token.isEmpty {
                guard seenTokens.insert(token).inserted else {
                    throw JiraCodexError.jira("Jira returned a repeated pagination token.")
                }
                nextPageToken = token
            } else {
                nextPageToken = nil
            }
        } while nextPageToken != nil

        return results
    }

    public func issue(key: String) async throws -> JiraIssueDetails {
        let fields = [
            "summary", "description", "status", "issuetype", "priority",
            "assignee", "labels", "updated", "comment", "attachment", "parent", "subtasks",
        ].joined(separator: ",")
        let encoded = fields.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? fields
        let payload = try await request(
            path: "/rest/api/3/issue/\(key)?fields=\(encoded)",
            method: "GET"
        )
        guard let rawFields = payload["fields"] as? [String: Any] else {
            throw JiraCodexError.jira("Jira issue \(key) is missing its fields.")
        }

        let status = rawFields["status"] as? [String: Any] ?? [:]
        let statusCategory = status["statusCategory"] as? [String: Any] ?? [:]
        let issueType = rawFields["issuetype"] as? [String: Any] ?? [:]
        let priority = rawFields["priority"] as? [String: Any] ?? [:]
        let assignee = rawFields["assignee"] as? [String: Any]
        let commentContainer = rawFields["comment"] as? [String: Any] ?? [:]
        let comments = (commentContainer["comments"] as? [[String: Any]] ?? []).compactMap {
            comment -> JiraComment? in
            let author = comment["author"] as? [String: Any] ?? [:]
            let markdown = ADFConverter.markdown(from: comment["body"])
            guard !markdown.isEmpty else { return nil }
            return JiraComment(
                author: author["displayName"] as? String ?? "Unknown author",
                createdAt: comment["created"] as? String,
                bodyMarkdown: markdown
            )
        }
        let attachments = (rawFields["attachment"] as? [[String: Any]] ?? []).compactMap {
            attachment -> JiraAttachment? in
            guard
                let filename = attachment["filename"] as? String,
                let content = attachment["content"] as? String
            else {
                return nil
            }
            return JiraAttachment(
                filename: filename,
                mediaType: attachment["mimeType"] as? String ?? "application/octet-stream",
                size: attachment["size"] as? Int ?? 0,
                url: content
            )
        }
        let parent = rawFields["parent"] as? [String: Any]
        let subtasks = rawFields["subtasks"] as? [[String: Any]] ?? []
        return JiraIssueDetails(
            id: payload["id"] as? String ?? "",
            key: payload["key"] as? String ?? key,
            summary: rawFields["summary"] as? String ?? "(No summary)",
            descriptionMarkdown: ADFConverter.markdown(from: rawFields["description"]),
            status: status["name"] as? String ?? "Unknown",
            statusCategory: statusCategory["key"] as? String ?? "unknown",
            issueType: issueType["name"] as? String ?? "Unknown",
            priority: priority["name"] as? String ?? "Unknown",
            assigneeAccountID: assignee?["accountId"] as? String,
            labels: rawFields["labels"] as? [String] ?? [],
            updatedAt: rawFields["updated"] as? String,
            comments: comments,
            attachments: attachments,
            parentKey: parent?["key"] as? String,
            subtaskKeys: subtasks.compactMap { $0["key"] as? String }
        )
    }

    private func request(
        path: String,
        method: String,
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw JiraCodexError.invalidConfiguration("Could not construct the Jira request URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw JiraCodexError.jira("Jira did not return an HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = Self.jiraErrorMessage(data: data)
            if http.statusCode == 401 {
                throw JiraCodexError.jira(
                    "Jira rejected the credentials. Check the email and API token."
                )
            }
            throw JiraCodexError.jira(
                "Jira request failed with HTTP \(http.statusCode)\(message.map { ": \($0)" } ?? "")."
            )
        }
        guard
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw JiraCodexError.jira("Jira returned a non-object JSON response.")
        }
        return object
    }

    private static func parseSummary(_ raw: [String: Any]) throws -> JiraIssueSummary {
        guard
            let id = raw["id"] as? String,
            let key = raw["key"] as? String,
            let fields = raw["fields"] as? [String: Any]
        else {
            throw JiraCodexError.jira("Jira returned an issue without an ID, key, or fields.")
        }
        let status = fields["status"] as? [String: Any] ?? [:]
        let category = status["statusCategory"] as? [String: Any] ?? [:]
        let assignee = fields["assignee"] as? [String: Any]
        return JiraIssueSummary(
            id: id,
            key: key,
            summary: fields["summary"] as? String ?? "(No summary)",
            status: status["name"] as? String ?? "Unknown",
            statusCategory: category["key"] as? String ?? "unknown",
            assigneeAccountID: assignee?["accountId"] as? String,
            updatedAt: fields["updated"] as? String
        )
    }

    private static func jiraErrorMessage(data: Data) -> String? {
        guard
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        if let messages = payload["errorMessages"] as? [String], !messages.isEmpty {
            return messages.joined(separator: "; ")
        }
        return payload["message"] as? String
    }
}
