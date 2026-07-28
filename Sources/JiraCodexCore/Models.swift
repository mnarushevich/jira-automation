import CryptoKit
import Foundation

public enum AnalysisStatus: String, Codable, CaseIterable, Sendable {
    case notRequested = "not_requested"
    case pending
    case running
    case completed
    case failed
    case stale
}

public enum ImplementationStatus: String, Codable, CaseIterable, Sendable {
    case notApproved = "not_approved"
    case running
    case completed
    case failed
}

public struct JiraIssueSummary: Codable, Equatable, Sendable {
    public let id: String
    public let key: String
    public let summary: String
    public let status: String
    public let statusCategory: String
    public let assigneeAccountID: String?
    public let updatedAt: String?

    public init(
        id: String,
        key: String,
        summary: String,
        status: String,
        statusCategory: String,
        assigneeAccountID: String?,
        updatedAt: String?
    ) {
        self.id = id
        self.key = key
        self.summary = summary
        self.status = status
        self.statusCategory = statusCategory
        self.assigneeAccountID = assigneeAccountID
        self.updatedAt = updatedAt
    }
}

public struct JiraIssueDetails: Codable, Equatable, Sendable {
    public let id: String
    public let key: String
    public let summary: String
    public let descriptionMarkdown: String
    public let status: String
    public let statusCategory: String
    public let issueType: String
    public let priority: String
    public let assigneeAccountID: String?
    public let labels: [String]
    public let updatedAt: String?
    public let comments: [JiraComment]
    public let attachments: [JiraAttachment]
    public let parentKey: String?
    public let subtaskKeys: [String]

    public init(
        id: String,
        key: String,
        summary: String,
        descriptionMarkdown: String,
        status: String,
        statusCategory: String,
        issueType: String,
        priority: String,
        assigneeAccountID: String?,
        labels: [String],
        updatedAt: String?,
        comments: [JiraComment] = [],
        attachments: [JiraAttachment] = [],
        parentKey: String? = nil,
        subtaskKeys: [String] = []
    ) {
        self.id = id
        self.key = key
        self.summary = summary
        self.descriptionMarkdown = descriptionMarkdown
        self.status = status
        self.statusCategory = statusCategory
        self.issueType = issueType
        self.priority = priority
        self.assigneeAccountID = assigneeAccountID
        self.labels = labels
        self.updatedAt = updatedAt
        self.comments = comments
        self.attachments = attachments
        self.parentKey = parentKey
        self.subtaskKeys = subtaskKeys
    }
}

public struct JiraUser: Codable, Equatable, Sendable {
    public let accountID: String
    public let displayName: String

    public init(accountID: String, displayName: String) {
        self.accountID = accountID
        self.displayName = displayName
    }
}

public struct JiraComment: Codable, Equatable, Sendable {
    public let author: String
    public let createdAt: String?
    public let bodyMarkdown: String

    public init(author: String, createdAt: String?, bodyMarkdown: String) {
        self.author = author
        self.createdAt = createdAt
        self.bodyMarkdown = bodyMarkdown
    }
}

public struct JiraAttachment: Codable, Equatable, Sendable {
    public let filename: String
    public let mediaType: String
    public let size: Int
    public let url: String

    public init(filename: String, mediaType: String, size: Int, url: String) {
        self.filename = filename
        self.mediaType = mediaType
        self.size = size
        self.url = url
    }
}

/// A stable digest of Jira fields that can change the requested implementation.
///
/// Workflow-only fields such as status, status category, assignee, and Jira's broad
/// `updated` timestamp are intentionally excluded.
public enum JiraRequirementFingerprint {
    public static func make(_ issue: JiraIssueDetails) -> String {
        let snapshot = Snapshot(
            summary: issue.summary,
            descriptionMarkdown: issue.descriptionMarkdown,
            issueType: issue.issueType,
            priority: issue.priority,
            labels: issue.labels.sorted(),
            comments: issue.comments.map {
                Comment(author: $0.author, createdAt: $0.createdAt, bodyMarkdown: $0.bodyMarkdown)
            },
            attachments: issue.attachments
                .map {
                    Attachment(
                        filename: $0.filename,
                        mediaType: $0.mediaType,
                        size: $0.size,
                        url: $0.url
                    )
                }
                .sorted {
                    ($0.filename, $0.url, $0.size) < ($1.filename, $1.url, $1.size)
                },
            parentKey: issue.parentKey,
            subtaskKeys: issue.subtaskKeys.sorted()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(snapshot)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private struct Snapshot: Encodable {
        let summary: String
        let descriptionMarkdown: String
        let issueType: String
        let priority: String
        let labels: [String]
        let comments: [Comment]
        let attachments: [Attachment]
        let parentKey: String?
        let subtaskKeys: [String]
    }

    private struct Comment: Encodable {
        let author: String
        let createdAt: String?
        let bodyMarkdown: String
    }

    private struct Attachment: Encodable {
        let filename: String
        let mediaType: String
        let size: Int
        let url: String
    }
}

public struct Ticket: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { key }

    public let key: String
    public var jiraID: String
    public var summary: String
    public var status: String
    public var statusCategory: String
    public var assigneeAccountID: String?
    public var jiraUpdatedAt: String?
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    public var currentlyAssigned: Bool
    public var notificationSent: Bool
    public var analysisStatus: AnalysisStatus
    public var analyzedUpdatedAt: String?
    public var analysisRequirementsFingerprint: String?
    public var analyzedRepositoryCommit: String?
    public var analysisReportPath: String?
    public var codexThreadID: String?
    public var analysisError: String?
    public var implementationStatus: ImplementationStatus
    public var branchName: String?
    public var worktreePath: String?
    public var implementationReportPath: String?
    public var implementationError: String?

    public init(
        key: String,
        jiraID: String,
        summary: String,
        status: String,
        statusCategory: String,
        assigneeAccountID: String?,
        jiraUpdatedAt: String?,
        firstSeenAt: Date = Date(),
        lastSeenAt: Date = Date(),
        currentlyAssigned: Bool = true,
        notificationSent: Bool = false,
        analysisStatus: AnalysisStatus = .notRequested,
        analyzedUpdatedAt: String? = nil,
        analysisRequirementsFingerprint: String? = nil,
        analyzedRepositoryCommit: String? = nil,
        analysisReportPath: String? = nil,
        codexThreadID: String? = nil,
        analysisError: String? = nil,
        implementationStatus: ImplementationStatus = .notApproved,
        branchName: String? = nil,
        worktreePath: String? = nil,
        implementationReportPath: String? = nil,
        implementationError: String? = nil
    ) {
        self.key = key
        self.jiraID = jiraID
        self.summary = summary
        self.status = status
        self.statusCategory = statusCategory
        self.assigneeAccountID = assigneeAccountID
        self.jiraUpdatedAt = jiraUpdatedAt
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
        self.currentlyAssigned = currentlyAssigned
        self.notificationSent = notificationSent
        self.analysisStatus = analysisStatus
        self.analyzedUpdatedAt = analyzedUpdatedAt
        self.analysisRequirementsFingerprint = analysisRequirementsFingerprint
        self.analyzedRepositoryCommit = analyzedRepositoryCommit
        self.analysisReportPath = analysisReportPath
        self.codexThreadID = codexThreadID
        self.analysisError = analysisError
        self.implementationStatus = implementationStatus
        self.branchName = branchName
        self.worktreePath = worktreePath
        self.implementationReportPath = implementationReportPath
        self.implementationError = implementationError
    }
}

public struct PollResult: Sendable {
    public let issuesFound: Int
    public let newAssignments: [Ticket]
    public let analysisKeys: [String]

    public init(issuesFound: Int, newAssignments: [Ticket], analysisKeys: [String]) {
        self.issuesFound = issuesFound
        self.newAssignments = newAssignments
        self.analysisKeys = analysisKeys
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var jiraBaseURL: String = ""
    public var jiraEmail: String = ""
    public var jiraJQL: String =
        "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"
    public var databaseHost: String = "127.0.0.1"
    public var databasePort: Int = 3306
    public var databaseName: String = "jira_codex"
    public var databaseUsername: String = "jira_codex"
    public var databaseUseTLS: Bool = false
    public var repositoryPath: String = ""
    public var defaultBranch: String = "main"
    public var codexExecutable: String = "codex"
    public var worktreesPath: String = ""
    public var reportsPath: String = ""
    public var logsPath: String = ""
    public var pollIntervalSeconds: Double = 60
    public var autoAnalyze = true
    public var notifyOnInitialSync = false
    public var fetchBeforeImplementation = true
    public var codexTimeoutSeconds: Double = 3600

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case jiraBaseURL
        case jiraEmail
        case jiraJQL
        case databaseHost
        case databasePort
        case databaseName
        case databaseUsername
        case databaseUseTLS
        case repositoryPath
        case defaultBranch
        case codexExecutable
        case worktreesPath
        case reportsPath
        case logsPath
        case pollIntervalSeconds
        case autoAnalyze
        case notifyOnInitialSync
        case fetchBeforeImplementation
        case codexTimeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        jiraBaseURL = try values.decodeIfPresent(String.self, forKey: .jiraBaseURL) ?? ""
        jiraEmail = try values.decodeIfPresent(String.self, forKey: .jiraEmail) ?? ""
        jiraJQL = try values.decodeIfPresent(String.self, forKey: .jiraJQL)
            ?? "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"
        databaseHost = try values.decodeIfPresent(String.self, forKey: .databaseHost)
            ?? "127.0.0.1"
        databasePort = try values.decodeIfPresent(Int.self, forKey: .databasePort) ?? 3306
        databaseName = try values.decodeIfPresent(String.self, forKey: .databaseName)
            ?? "jira_codex"
        databaseUsername = try values.decodeIfPresent(String.self, forKey: .databaseUsername)
            ?? "jira_codex"
        databaseUseTLS = try values.decodeIfPresent(Bool.self, forKey: .databaseUseTLS) ?? false
        repositoryPath = try values.decodeIfPresent(String.self, forKey: .repositoryPath) ?? ""
        defaultBranch = try values.decodeIfPresent(String.self, forKey: .defaultBranch) ?? "main"
        codexExecutable = try values.decodeIfPresent(String.self, forKey: .codexExecutable)
            ?? "codex"
        worktreesPath = try values.decodeIfPresent(String.self, forKey: .worktreesPath) ?? ""
        reportsPath = try values.decodeIfPresent(String.self, forKey: .reportsPath) ?? ""
        logsPath = try values.decodeIfPresent(String.self, forKey: .logsPath) ?? ""
        pollIntervalSeconds = try values.decodeIfPresent(
            Double.self,
            forKey: .pollIntervalSeconds
        ) ?? 60
        autoAnalyze = try values.decodeIfPresent(Bool.self, forKey: .autoAnalyze) ?? true
        notifyOnInitialSync = try values.decodeIfPresent(
            Bool.self,
            forKey: .notifyOnInitialSync
        ) ?? false
        fetchBeforeImplementation = try values.decodeIfPresent(
            Bool.self,
            forKey: .fetchBeforeImplementation
        ) ?? true
        codexTimeoutSeconds = try values.decodeIfPresent(
            Double.self,
            forKey: .codexTimeoutSeconds
        ) ?? 3600
    }

    public mutating func populateDefaultStoragePaths() {
        if worktreesPath.isEmpty {
            worktreesPath = Self.defaultStoragePath(component: "worktrees")
        }
        if reportsPath.isEmpty {
            reportsPath = Self.defaultStoragePath(component: "reports")
        }
        if logsPath.isEmpty {
            logsPath = Self.defaultStoragePath(component: "logs")
        }
    }

    public var isComplete: Bool {
        guard
            let url = URL(string: jiraBaseURL),
            let scheme = url.scheme?.lowercased(),
            scheme == "https",
            !jiraEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !databaseHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            (1...65_535).contains(databasePort),
            Self.isSafeDatabaseIdentifier(databaseName),
            !databaseUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !repositoryPath.isEmpty,
            repositoryPath.hasPrefix("/"),
            !defaultBranch.isEmpty,
            !codexExecutable.isEmpty,
            Self.isAbsoluteStoragePath(worktreesPath),
            Self.isAbsoluteStoragePath(reportsPath),
            Self.isAbsoluteStoragePath(logsPath)
        else {
            return false
        }
        return true
    }

    public var normalizedBaseURL: String {
        jiraBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    public var mysqlConfiguration: MySQLConnectionSettings {
        MySQLConnectionSettings(
            host: databaseHost.trimmingCharacters(in: .whitespacesAndNewlines),
            port: databasePort,
            database: databaseName,
            username: databaseUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            useTLS: databaseUseTLS
        )
    }

    private static func defaultStoragePath(component: String) -> String {
        let root = (
            try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
        ) ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return root
            .appendingPathComponent("JiraCodex", isDirectory: true)
            .appendingPathComponent(component, isDirectory: true)
            .path
    }

    private static func isAbsoluteStoragePath(_ path: String) -> Bool {
        path.hasPrefix("/") && path != "/"
    }

    private static func isSafeDatabaseIdentifier(_ value: String) -> Bool {
        value.range(
            of: #"^[A-Za-z0-9_]+$"#,
            options: .regularExpression
        ) != nil
    }
}

public struct MySQLConnectionSettings: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let database: String
    public let username: String
    public let useTLS: Bool

    public init(
        host: String,
        port: Int,
        database: String,
        username: String,
        useTLS: Bool
    ) {
        self.host = host
        self.port = port
        self.database = database
        self.username = username
        self.useTLS = useTLS
    }
}

public enum JiraCodexError: LocalizedError, Equatable {
    case invalidConfiguration(String)
    case jira(String)
    case persistence(String)
    case workflow(String)
    case process(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message),
             .jira(let message),
             .persistence(let message),
             .workflow(let message),
             .process(let message):
            return message
        }
    }
}
