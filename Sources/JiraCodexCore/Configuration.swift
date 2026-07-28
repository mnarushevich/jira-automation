import Foundation
import Security
import UserNotifications

public struct SettingsStore {
    public static let defaultKey = "JiraCodex.AppSettings.v1"

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> AppSettings {
        guard
            let data = defaults.data(forKey: key),
            let settings = try? JSONDecoder().decode(AppSettings.self, from: data)
        else {
            return AppSettings()
        }
        return settings
    }

    public func save(_ settings: AppSettings) throws {
        let data = try JSONEncoder().encode(settings)
        defaults.set(data, forKey: key)
    }
}

public struct KeychainStore: Sendable {
    public static let service = "com.maksim.jira-codex"
    public static let jiraTokenAccount = "jira-api-token"
    public static let databasePasswordAccount = "mysql-password"

    private let service: String

    public init(service: String = service) {
        self.service = service
    }

    public func jiraToken() throws -> String? {
        try secret(account: Self.jiraTokenAccount)
    }

    public func databasePassword() throws -> String? {
        try secret(account: Self.databasePasswordAccount)
    }

    public func setJiraToken(_ token: String) throws {
        try setSecret(
            token.trimmingCharacters(in: .whitespacesAndNewlines),
            account: Self.jiraTokenAccount
        )
    }

    public func setDatabasePassword(_ password: String) throws {
        try setSecret(password, account: Self.databasePasswordAccount)
    }

    private func secret(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw JiraCodexError.invalidConfiguration(
                "Could not read a credential from Keychain (status \(status))."
            )
        }
        guard
            let data = result as? Data,
            let token = String(data: data, encoding: .utf8)
        else {
            throw JiraCodexError.invalidConfiguration(
                "A credential stored in Keychain is invalid."
            )
        }
        return token
    }

    private func setSecret(_ secret: String, account: String) throws {
        if secret.isEmpty {
            try deleteSecret(account: account)
            return
        }
        let data = Data(secret.utf8)
        let query = baseQuery(account: account)
        let attributes = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw JiraCodexError.invalidConfiguration(
                    "Could not store a credential in Keychain (status \(addStatus))."
                )
            }
        } else if updateStatus != errSecSuccess {
            throw JiraCodexError.invalidConfiguration(
                "Could not update a credential in Keychain (status \(updateStatus))."
            )
        }
    }

    public func deleteJiraToken() throws {
        try deleteSecret(account: Self.jiraTokenAccount)
    }

    private func deleteSecret(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw JiraCodexError.invalidConfiguration(
                "Could not remove a credential from Keychain (status \(status))."
            )
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
    }
}

public struct ApplicationPaths: Sendable {
    public let reports: URL
    public let worktrees: URL
    public let logs: URL

    public init(root: URL) throws {
        try self.init(
            worktrees: root.appendingPathComponent("worktrees", isDirectory: true),
            reports: root.appendingPathComponent("reports", isDirectory: true),
            logs: root.appendingPathComponent("logs", isDirectory: true)
        )
    }

    public init(worktrees: URL, reports: URL, logs: URL) throws {
        self.worktrees = try Self.validate(directory: worktrees, label: "Worktrees")
        self.reports = try Self.validate(directory: reports, label: "Reports")
        self.logs = try Self.validate(directory: logs, label: "Logs")
        for directory in [self.worktrees, self.reports, self.logs] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    public static func `default`() throws -> ApplicationPaths {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return try ApplicationPaths(
            root: base.appendingPathComponent("JiraCodex", isDirectory: true)
        )
    }

    public static func from(settings: AppSettings) throws -> ApplicationPaths {
        try ApplicationPaths(
            worktrees: URL(fileURLWithPath: settings.worktreesPath, isDirectory: true),
            reports: URL(fileURLWithPath: settings.reportsPath, isDirectory: true),
            logs: URL(fileURLWithPath: settings.logsPath, isDirectory: true)
        )
    }

    public func reportDirectory(repositoryName: String, issueKey: String) throws -> URL {
        let directory = reports
            .appendingPathComponent(repositoryName, isDirectory: true)
            .appendingPathComponent(issueKey, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    public var auditLog: URL {
        logs.appendingPathComponent("jira-codex.log")
    }

    private static func validate(directory: URL, label: String) throws -> URL {
        let standardized = directory.standardizedFileURL
        guard standardized.path.hasPrefix("/"), standardized.path != "/" else {
            throw JiraCodexError.invalidConfiguration(
                "\(label) directory must be an absolute path and cannot be the filesystem root."
            )
        }
        return standardized
    }
}

public actor AuditLogger {
    private let fileURL: URL
    private let formatter = ISO8601DateFormatter()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func log(_ message: String) {
        let sanitized = message.replacingOccurrences(of: "\n", with: " ")
        let line = "\(formatter.string(from: Date())) \(sanitized)\n"
        do {
            let data = Data(line.utf8)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            } else {
                try data.write(to: fileURL, options: .atomic)
            }
        } catch {
            // Logging must never interrupt ticket processing.
        }
    }
}

public struct NativeNotifier: Sendable {
    public init() {}

    public func requestAuthorization() async {
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .badge, .sound])
    }

    public func notifyAssignment(ticket: Ticket, jiraBaseURL: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Jira ticket assigned: \(ticket.key)"
        content.body = ticket.summary
        content.sound = .default
        content.userInfo = [
            "issueKey": ticket.key,
            "issueURL": "\(jiraBaseURL)/browse/\(ticket.key)",
        ]
        let request = UNNotificationRequest(
            identifier: "assignment-\(ticket.key)-\(ticket.jiraUpdatedAt ?? "unknown")",
            content: content,
            trigger: nil
        )
        try await UNUserNotificationCenter.current().add(request)
    }

    public func notifyAnalysisCompleted(issueKey: String, reportPath: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Codex analysis ready"
        content.body = "\(issueKey) is ready for your review."
        content.sound = .default
        content.userInfo = ["issueKey": issueKey, "reportPath": reportPath]
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: "analysis-\(issueKey)",
                content: content,
                trigger: nil
            )
        )
    }

    public func notifyImplementationCompleted(issueKey: String, worktreePath: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = "Codex implementation finished"
        content.body = "\(issueKey) is ready for local review."
        content.sound = .default
        content.userInfo = ["issueKey": issueKey, "worktreePath": worktreePath]
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: "implementation-\(issueKey)",
                content: content,
                trigger: nil
            )
        )
    }
}
