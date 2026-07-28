import Foundation
import MySQLNIO
import NIOCore
import NIOPosix

public protocol TicketStoring: Actor {
    func prepare() async throws
    func close() async
    func synchronize(
        _ issues: [JiraIssueSummary],
        notifyOnInitialSync: Bool,
        autoAnalyze: Bool,
        now: Date
    ) async throws -> PollResult
    func tickets() async throws -> [Ticket]
    func ticket(key: String) async throws -> Ticket?
    func pendingNotificationTickets() async throws -> [Ticket]
    func upsert(details: JiraIssueDetails, now: Date) async throws
    func markNotificationSent(key: String) async throws
    func requestAnalysis(key: String, force: Bool) async throws
    func markAnalysisRunning(key: String) async throws
    func markAnalysisCompleted(
        key: String,
        analyzedUpdatedAt: String?,
        requirementsFingerprint: String,
        repositoryCommit: String,
        reportPath: String,
        threadID: String
    ) async throws
    func markAnalysisFailed(key: String, error: String) async throws
    func markImplementationRunning(
        key: String,
        branchName: String,
        worktreePath: String,
        reportPath: String
    ) async throws
    func markImplementationCompleted(key: String, reportPath: String) async throws
    func markImplementationFailed(key: String, error: String) async throws
    func recoverInterruptedJobs() async throws
}

public extension TicketStoring {
    func synchronize(
        _ issues: [JiraIssueSummary],
        notifyOnInitialSync: Bool,
        autoAnalyze: Bool
    ) async throws -> PollResult {
        try await synchronize(
            issues,
            notifyOnInitialSync: notifyOnInitialSync,
            autoAnalyze: autoAnalyze,
            now: Date()
        )
    }

    func upsert(details: JiraIssueDetails) async throws {
        try await upsert(details: details, now: Date())
    }
}

/// MySQL-backed production ticket storage.
public actor TicketStore: TicketStoring {
    private let configuration: MySQLConnectionSettings
    private let password: String
    private let mutex = AsyncMutex()
    private var connection: MySQLConnection?

    public init(configuration: MySQLConnectionSettings, password: String) {
        self.configuration = configuration
        self.password = password
    }

    public func prepare() async throws {
        await mutex.acquire()
        defer { mutex.release() }
        do {
            let connection = try await connected()
            _ = try await connection.simpleQuery("SELECT 1").get()
            try await migrate(connection)
        } catch {
            throw persistenceError("Could not connect to MySQL or prepare its schema", error)
        }
    }

    public func close() async {
        await mutex.acquire()
        defer { mutex.release() }
        guard let connection else { return }
        try? await connection.close().get()
        self.connection = nil
    }

    public func synchronize(
        _ issues: [JiraIssueSummary],
        notifyOnInitialSync: Bool,
        autoAnalyze: Bool,
        now: Date = Date()
    ) async throws -> PollResult {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        _ = try await connection.simpleQuery("START TRANSACTION").get()
        do {
            let initialSyncCompleted =
                try await metaValue("initial_sync_completed", connection: connection) == "1"
            let existing = try await loadAllTickets(connection)
            let reconciliation = TicketReconciler.synchronize(
                existing: existing,
                issues: issues,
                initialSyncCompleted: initialSyncCompleted,
                notifyOnInitialSync: notifyOnInitialSync,
                autoAnalyze: autoAnalyze,
                now: now
            )
            for ticket in reconciliation.tickets {
                try await save(ticket, connection: connection)
            }
            try await setMetaValue(
                "initial_sync_completed",
                value: "1",
                connection: connection
            )
            try await setMetaValue(
                "last_successful_poll_at",
                value: ISO8601DateFormatter().string(from: now),
                connection: connection
            )
            _ = try await connection.simpleQuery("COMMIT").get()
            return reconciliation.result
        } catch {
            _ = try? await connection.simpleQuery("ROLLBACK").get()
            throw persistenceError("Could not synchronize Jira tickets in MySQL", error)
        }
    }

    public func tickets() async throws -> [Ticket] {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        return try await loadAllTickets(connection)
    }

    public func ticket(key: String) async throws -> Ticket? {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        return try await loadTicket(key: key, connection: connection)
    }

    public func pendingNotificationTickets() async throws -> [Ticket] {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        return try await loadAllTickets(connection)
            .filter { $0.currentlyAssigned && !$0.notificationSent }
    }

    public func upsert(details: JiraIssueDetails, now: Date = Date()) async throws {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        var ticket = try await loadTicket(key: details.key, connection: connection) ?? Ticket(
            key: details.key,
            jiraID: details.id,
            summary: details.summary,
            status: details.status,
            statusCategory: details.statusCategory,
            assigneeAccountID: details.assigneeAccountID,
            jiraUpdatedAt: details.updatedAt,
            firstSeenAt: now,
            lastSeenAt: now,
            notificationSent: true
        )
        TicketReconciler.apply(details: details, now: now, to: &ticket)
        try await save(ticket, connection: connection)
    }

    public func markNotificationSent(key: String) async throws {
        try await mutate(key: key) { $0.notificationSent = true }
    }

    public func requestAnalysis(key: String, force: Bool) async throws {
        try await mutate(key: key) {
            try TicketReconciler.requestAnalysis(ticket: &$0, force: force)
        }
    }

    public func markAnalysisRunning(key: String) async throws {
        try await mutate(key: key) {
            try TicketReconciler.markAnalysisRunning(ticket: &$0)
        }
    }

    public func markAnalysisCompleted(
        key: String,
        analyzedUpdatedAt: String?,
        requirementsFingerprint: String,
        repositoryCommit: String,
        reportPath: String,
        threadID: String
    ) async throws {
        try await mutate(key: key) {
            $0.analysisStatus = .completed
            $0.analyzedUpdatedAt = analyzedUpdatedAt
            $0.analysisRequirementsFingerprint = requirementsFingerprint
            $0.analyzedRepositoryCommit = repositoryCommit
            $0.analysisReportPath = reportPath
            $0.codexThreadID = threadID
            $0.analysisError = nil
        }
    }

    public func markAnalysisFailed(key: String, error: String) async throws {
        try await mutate(key: key) {
            $0.analysisStatus = .failed
            $0.analysisError = error
        }
    }

    public func markImplementationRunning(
        key: String,
        branchName: String,
        worktreePath: String,
        reportPath: String
    ) async throws {
        try await mutate(key: key) {
            try TicketReconciler.markImplementationRunning(
                ticket: &$0,
                branchName: branchName,
                worktreePath: worktreePath,
                reportPath: reportPath
            )
        }
    }

    public func markImplementationCompleted(key: String, reportPath: String) async throws {
        try await mutate(key: key) {
            $0.implementationStatus = .completed
            $0.implementationReportPath = reportPath
            $0.implementationError = nil
        }
    }

    public func markImplementationFailed(key: String, error: String) async throws {
        try await mutate(key: key) {
            $0.implementationStatus = .failed
            $0.implementationError = error
        }
    }

    public func recoverInterruptedJobs() async throws {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        for var ticket in try await loadAllTickets(connection) {
            TicketReconciler.recoverInterruptedJobs(ticket: &ticket)
            try await save(ticket, connection: connection)
        }
    }

    private func mutate(
        key: String,
        body: (inout Ticket) throws -> Void
    ) async throws {
        await mutex.acquire()
        defer { mutex.release() }
        let connection = try await connected()
        guard var ticket = try await loadTicket(key: key, connection: connection) else {
            throw JiraCodexError.persistence("No stored Jira ticket exists for \(key).")
        }
        try body(&ticket)
        try await save(ticket, connection: connection)
    }

    private func connected() async throws -> MySQLConnection {
        if let connection, !connection.isClosed {
            return connection
        }
        let address = try SocketAddress.makeAddressResolvingHost(
            configuration.host,
            port: configuration.port
        )
        let future: EventLoopFuture<MySQLConnection>
        if configuration.useTLS {
            future = MySQLConnection.connect(
                to: address,
                username: configuration.username,
                database: configuration.database,
                password: password,
                serverHostname: configuration.host,
                on: MySQLRuntime.eventLoopGroup.next()
            )
        } else {
            future = MySQLConnection.connect(
                to: address,
                username: configuration.username,
                database: configuration.database,
                password: password,
                tlsConfiguration: nil,
                serverHostname: nil,
                on: MySQLRuntime.eventLoopGroup.next()
            )
        }
        do {
            let connection = try await future.get()
            self.connection = connection
            return connection
        } catch {
            throw persistenceError(
                "MySQL connection to \(configuration.host):\(configuration.port)/\(configuration.database) failed",
                error
            )
        }
    }

    private func migrate(_ connection: MySQLConnection) async throws {
        _ = try await connection.simpleQuery(
            """
            CREATE TABLE IF NOT EXISTS jira_codex_tickets (
                issue_key VARCHAR(64) PRIMARY KEY,
                jira_id VARCHAR(64) NOT NULL,
                summary TEXT NOT NULL,
                status VARCHAR(255) NOT NULL,
                status_category VARCHAR(64) NOT NULL,
                assignee_account_id VARCHAR(255) NULL,
                jira_updated_at VARCHAR(64) NULL,
                first_seen_at DOUBLE NOT NULL,
                last_seen_at DOUBLE NOT NULL,
                currently_assigned TINYINT(1) NOT NULL,
                notification_sent TINYINT(1) NOT NULL,
                analysis_status VARCHAR(32) NOT NULL,
                analyzed_updated_at VARCHAR(64) NULL,
                analysis_requirements_fingerprint CHAR(64) NULL,
                analyzed_repository_commit VARCHAR(64) NULL,
                analysis_report_path TEXT NULL,
                codex_thread_id VARCHAR(255) NULL,
                analysis_error TEXT NULL,
                implementation_status VARCHAR(32) NOT NULL,
                branch_name VARCHAR(255) NULL,
                worktree_path TEXT NULL,
                implementation_report_path TEXT NULL,
                implementation_error TEXT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """
        ).get()
        _ = try await connection.simpleQuery(
            """
            CREATE TABLE IF NOT EXISTS jira_codex_service_state (
                state_name VARCHAR(64) PRIMARY KEY,
                state_value TEXT NOT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
            """
        ).get()
        let fingerprintColumns = try await connection.query(
            """
            SELECT COLUMN_NAME
            FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = ?
              AND TABLE_NAME = 'jira_codex_tickets'
              AND COLUMN_NAME = 'analysis_requirements_fingerprint'
            """,
            [.init(string: configuration.database)]
        ).get()
        if fingerprintColumns.isEmpty {
            _ = try await connection.simpleQuery(
                """
                ALTER TABLE jira_codex_tickets
                ADD COLUMN analysis_requirements_fingerprint CHAR(64) NULL
                AFTER analyzed_updated_at
                """
            ).get()
        }
    }

    private func metaValue(
        _ name: String,
        connection: MySQLConnection
    ) async throws -> String? {
        let rows = try await connection.query(
            "SELECT state_value FROM jira_codex_service_state WHERE state_name = ?",
            [.init(string: name)]
        ).get()
        return rows.first?.column("state_value")?.string
    }

    private func setMetaValue(
        _ name: String,
        value: String,
        connection: MySQLConnection
    ) async throws {
        _ = try await connection.query(
            """
            INSERT INTO jira_codex_service_state(state_name, state_value)
            VALUES(?, ?)
            ON DUPLICATE KEY UPDATE state_value = VALUES(state_value)
            """,
            [.init(string: name), .init(string: value)]
        ).get()
    }

    private func loadAllTickets(_ connection: MySQLConnection) async throws -> [Ticket] {
        let rows = try await connection.simpleQuery(
            "\(Self.ticketSelect) ORDER BY currently_assigned DESC, last_seen_at DESC, issue_key"
        ).get()
        return rows.map(Self.ticket(from:))
    }

    private func loadTicket(
        key: String,
        connection: MySQLConnection
    ) async throws -> Ticket? {
        let rows = try await connection.query(
            "\(Self.ticketSelect) WHERE issue_key = ?",
            [.init(string: key)]
        ).get()
        return rows.first.map(Self.ticket(from:))
    }

    private func save(_ ticket: Ticket, connection: MySQLConnection) async throws {
        _ = try await connection.query(
            """
            INSERT INTO jira_codex_tickets(
                issue_key, jira_id, summary, status, status_category,
                assignee_account_id, jira_updated_at, first_seen_at, last_seen_at,
                currently_assigned, notification_sent, analysis_status,
                analyzed_updated_at, analysis_requirements_fingerprint,
                analyzed_repository_commit, analysis_report_path,
                codex_thread_id, analysis_error, implementation_status, branch_name,
                worktree_path, implementation_report_path, implementation_error
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON DUPLICATE KEY UPDATE
                jira_id = VALUES(jira_id),
                summary = VALUES(summary),
                status = VALUES(status),
                status_category = VALUES(status_category),
                assignee_account_id = VALUES(assignee_account_id),
                jira_updated_at = VALUES(jira_updated_at),
                first_seen_at = VALUES(first_seen_at),
                last_seen_at = VALUES(last_seen_at),
                currently_assigned = VALUES(currently_assigned),
                notification_sent = VALUES(notification_sent),
                analysis_status = VALUES(analysis_status),
                analyzed_updated_at = VALUES(analyzed_updated_at),
                analysis_requirements_fingerprint = VALUES(analysis_requirements_fingerprint),
                analyzed_repository_commit = VALUES(analyzed_repository_commit),
                analysis_report_path = VALUES(analysis_report_path),
                codex_thread_id = VALUES(codex_thread_id),
                analysis_error = VALUES(analysis_error),
                implementation_status = VALUES(implementation_status),
                branch_name = VALUES(branch_name),
                worktree_path = VALUES(worktree_path),
                implementation_report_path = VALUES(implementation_report_path),
                implementation_error = VALUES(implementation_error)
            """,
            [
                .init(string: ticket.key),
                .init(string: ticket.jiraID),
                .init(string: ticket.summary),
                .init(string: ticket.status),
                .init(string: ticket.statusCategory),
                .optionalString(ticket.assigneeAccountID),
                .optionalString(ticket.jiraUpdatedAt),
                .init(double: ticket.firstSeenAt.timeIntervalSince1970),
                .init(double: ticket.lastSeenAt.timeIntervalSince1970),
                .init(bool: ticket.currentlyAssigned),
                .init(bool: ticket.notificationSent),
                .init(string: ticket.analysisStatus.rawValue),
                .optionalString(ticket.analyzedUpdatedAt),
                .optionalString(ticket.analysisRequirementsFingerprint),
                .optionalString(ticket.analyzedRepositoryCommit),
                .optionalString(ticket.analysisReportPath),
                .optionalString(ticket.codexThreadID),
                .optionalString(ticket.analysisError),
                .init(string: ticket.implementationStatus.rawValue),
                .optionalString(ticket.branchName),
                .optionalString(ticket.worktreePath),
                .optionalString(ticket.implementationReportPath),
                .optionalString(ticket.implementationError),
            ]
        ).get()
    }

    private static let ticketSelect =
        """
        SELECT issue_key, jira_id, summary, status, status_category,
               assignee_account_id, jira_updated_at, first_seen_at, last_seen_at,
               currently_assigned, notification_sent, analysis_status,
               analyzed_updated_at, analysis_requirements_fingerprint,
               analyzed_repository_commit, analysis_report_path,
               codex_thread_id, analysis_error, implementation_status, branch_name,
               worktree_path, implementation_report_path, implementation_error
        FROM jira_codex_tickets
        """

    private static func ticket(from row: MySQLRow) -> Ticket {
        Ticket(
            key: row.string("issue_key"),
            jiraID: row.string("jira_id"),
            summary: row.string("summary"),
            status: row.string("status", fallback: "Unknown"),
            statusCategory: row.string("status_category", fallback: "unknown"),
            assigneeAccountID: row.optionalString("assignee_account_id"),
            jiraUpdatedAt: row.optionalString("jira_updated_at"),
            firstSeenAt: Date(timeIntervalSince1970: row.double("first_seen_at")),
            lastSeenAt: Date(timeIntervalSince1970: row.double("last_seen_at")),
            currentlyAssigned: row.bool("currently_assigned"),
            notificationSent: row.bool("notification_sent"),
            analysisStatus: AnalysisStatus(
                rawValue: row.string("analysis_status")
            ) ?? .notRequested,
            analyzedUpdatedAt: row.optionalString("analyzed_updated_at"),
            analysisRequirementsFingerprint: row.optionalString(
                "analysis_requirements_fingerprint"
            ),
            analyzedRepositoryCommit: row.optionalString("analyzed_repository_commit"),
            analysisReportPath: row.optionalString("analysis_report_path"),
            codexThreadID: row.optionalString("codex_thread_id"),
            analysisError: row.optionalString("analysis_error"),
            implementationStatus: ImplementationStatus(
                rawValue: row.string("implementation_status")
            ) ?? .notApproved,
            branchName: row.optionalString("branch_name"),
            worktreePath: row.optionalString("worktree_path"),
            implementationReportPath: row.optionalString("implementation_report_path"),
            implementationError: row.optionalString("implementation_error")
        )
    }

    private func persistenceError(_ context: String, _ error: Error) -> JiraCodexError {
        if let error = error as? JiraCodexError {
            return error
        }
        return .persistence("\(context): \(String(describing: error))")
    }
}

/// In-memory implementation used by deterministic unit and executable checks.
public actor MemoryTicketStore: TicketStoring {
    private var storedTickets: [String: Ticket]
    private var initialSyncCompleted = false

    public init(tickets: [Ticket] = []) {
        storedTickets = Dictionary(uniqueKeysWithValues: tickets.map { ($0.key, $0) })
    }

    public func prepare() async throws {}
    public func close() async {}

    public func synchronize(
        _ issues: [JiraIssueSummary],
        notifyOnInitialSync: Bool,
        autoAnalyze: Bool,
        now: Date = Date()
    ) async throws -> PollResult {
        let reconciliation = TicketReconciler.synchronize(
            existing: Array(storedTickets.values),
            issues: issues,
            initialSyncCompleted: initialSyncCompleted,
            notifyOnInitialSync: notifyOnInitialSync,
            autoAnalyze: autoAnalyze,
            now: now
        )
        storedTickets = Dictionary(
            uniqueKeysWithValues: reconciliation.tickets.map { ($0.key, $0) }
        )
        initialSyncCompleted = true
        return reconciliation.result
    }

    public func tickets() async throws -> [Ticket] {
        storedTickets.values.sorted {
            if $0.currentlyAssigned != $1.currentlyAssigned {
                return $0.currentlyAssigned && !$1.currentlyAssigned
            }
            if $0.lastSeenAt != $1.lastSeenAt {
                return $0.lastSeenAt > $1.lastSeenAt
            }
            return $0.key < $1.key
        }
    }

    public func ticket(key: String) async throws -> Ticket? {
        storedTickets[key]
    }

    public func pendingNotificationTickets() async throws -> [Ticket] {
        let tickets = try await tickets()
        return tickets.filter { $0.currentlyAssigned && !$0.notificationSent }
    }

    public func upsert(details: JiraIssueDetails, now: Date = Date()) async throws {
        var ticket = storedTickets[details.key] ?? Ticket(
            key: details.key,
            jiraID: details.id,
            summary: details.summary,
            status: details.status,
            statusCategory: details.statusCategory,
            assigneeAccountID: details.assigneeAccountID,
            jiraUpdatedAt: details.updatedAt,
            firstSeenAt: now,
            lastSeenAt: now,
            notificationSent: true
        )
        TicketReconciler.apply(details: details, now: now, to: &ticket)
        storedTickets[ticket.key] = ticket
    }

    public func markNotificationSent(key: String) async throws {
        try mutate(key: key) { $0.notificationSent = true }
    }

    public func requestAnalysis(key: String, force: Bool) async throws {
        try mutate(key: key) {
            try TicketReconciler.requestAnalysis(ticket: &$0, force: force)
        }
    }

    public func markAnalysisRunning(key: String) async throws {
        try mutate(key: key) {
            try TicketReconciler.markAnalysisRunning(ticket: &$0)
        }
    }

    public func markAnalysisCompleted(
        key: String,
        analyzedUpdatedAt: String?,
        requirementsFingerprint: String,
        repositoryCommit: String,
        reportPath: String,
        threadID: String
    ) async throws {
        try mutate(key: key) {
            $0.analysisStatus = .completed
            $0.analyzedUpdatedAt = analyzedUpdatedAt
            $0.analysisRequirementsFingerprint = requirementsFingerprint
            $0.analyzedRepositoryCommit = repositoryCommit
            $0.analysisReportPath = reportPath
            $0.codexThreadID = threadID
            $0.analysisError = nil
        }
    }

    public func markAnalysisFailed(key: String, error: String) async throws {
        try mutate(key: key) {
            $0.analysisStatus = .failed
            $0.analysisError = error
        }
    }

    public func markImplementationRunning(
        key: String,
        branchName: String,
        worktreePath: String,
        reportPath: String
    ) async throws {
        try mutate(key: key) {
            try TicketReconciler.markImplementationRunning(
                ticket: &$0,
                branchName: branchName,
                worktreePath: worktreePath,
                reportPath: reportPath
            )
        }
    }

    public func markImplementationCompleted(key: String, reportPath: String) async throws {
        try mutate(key: key) {
            $0.implementationStatus = .completed
            $0.implementationReportPath = reportPath
            $0.implementationError = nil
        }
    }

    public func markImplementationFailed(key: String, error: String) async throws {
        try mutate(key: key) {
            $0.implementationStatus = .failed
            $0.implementationError = error
        }
    }

    public func recoverInterruptedJobs() async throws {
        for key in storedTickets.keys {
            try mutate(key: key) {
                TicketReconciler.recoverInterruptedJobs(ticket: &$0)
            }
        }
    }

    private func mutate(key: String, body: (inout Ticket) throws -> Void) throws {
        guard var ticket = storedTickets[key] else {
            throw JiraCodexError.persistence("No stored Jira ticket exists for \(key).")
        }
        try body(&ticket)
        storedTickets[key] = ticket
    }
}

private enum TicketReconciler {
    struct Reconciliation {
        let tickets: [Ticket]
        let result: PollResult
    }

    static func synchronize(
        existing: [Ticket],
        issues: [JiraIssueSummary],
        initialSyncCompleted: Bool,
        notifyOnInitialSync: Bool,
        autoAnalyze: Bool,
        now: Date
    ) -> Reconciliation {
        var tickets = Dictionary(uniqueKeysWithValues: existing.map { ($0.key, $0) })
        let observedKeys = Set(issues.map(\.key))
        var newAssignments: [Ticket] = []
        var analysisKeys: [String] = []

        for issue in issues {
            let previous = tickets[issue.key]
            let isNewAssignment = previous == nil || previous?.currentlyAssigned == false
            let shouldAct = isNewAssignment && (notifyOnInitialSync || initialSyncCompleted)
            var ticket = previous ?? Ticket(
                key: issue.key,
                jiraID: issue.id,
                summary: issue.summary,
                status: issue.status,
                statusCategory: issue.statusCategory,
                assigneeAccountID: issue.assigneeAccountID,
                jiraUpdatedAt: issue.updatedAt,
                firstSeenAt: now,
                lastSeenAt: now,
                notificationSent: !shouldAct
            )
            ticket.jiraID = issue.id
            ticket.summary = issue.summary
            ticket.status = issue.status
            ticket.statusCategory = issue.statusCategory
            ticket.assigneeAccountID = issue.assigneeAccountID
            ticket.jiraUpdatedAt = issue.updatedAt
            ticket.lastSeenAt = now
            ticket.currentlyAssigned = true

            if shouldAct {
                resetForNewAssignment(ticket: &ticket, autoAnalyze: autoAnalyze)
                newAssignments.append(ticket)
                if autoAnalyze {
                    analysisKeys.append(ticket.key)
                }
            }
            tickets[ticket.key] = ticket
        }

        for key in tickets.keys where !observedKeys.contains(key) {
            tickets[key]?.currentlyAssigned = false
            tickets[key]?.lastSeenAt = now
        }
        return Reconciliation(
            tickets: Array(tickets.values),
            result: PollResult(
                issuesFound: issues.count,
                newAssignments: newAssignments,
                analysisKeys: analysisKeys
            )
        )
    }

    static func apply(details: JiraIssueDetails, now: Date, to ticket: inout Ticket) {
        let currentFingerprint = JiraRequirementFingerprint.make(details)
        if let analyzedFingerprint = ticket.analysisRequirementsFingerprint {
            if ticket.analysisStatus == .completed, analyzedFingerprint != currentFingerprint {
                ticket.analysisStatus = .stale
                ticket.analysisError = "Jira requirements changed after analysis."
            } else if ticket.analysisStatus == .stale,
                analyzedFingerprint == currentFingerprint,
                ticket.analysisError == "Jira requirements changed after analysis."
            {
                ticket.analysisStatus = .completed
                ticket.analysisError = nil
            }
        }
        ticket.jiraID = details.id
        ticket.summary = details.summary
        ticket.status = details.status
        ticket.statusCategory = details.statusCategory
        ticket.assigneeAccountID = details.assigneeAccountID
        ticket.jiraUpdatedAt = details.updatedAt
        ticket.lastSeenAt = now
    }

    static func requestAnalysis(ticket: inout Ticket, force: Bool) throws {
        if ticket.analysisStatus == .running {
            throw JiraCodexError.workflow("Analysis is already running for \(ticket.key).")
        }
        if ticket.analysisStatus == .completed && !force {
            throw JiraCodexError.workflow(
                "Analysis already exists for \(ticket.key). Choose Reanalyze to replace it."
            )
        }
        ticket.analysisStatus = .pending
        ticket.analyzedUpdatedAt = nil
        ticket.analysisRequirementsFingerprint = nil
        ticket.analyzedRepositoryCommit = nil
        ticket.analysisReportPath = nil
        ticket.codexThreadID = nil
        ticket.analysisError = nil
        ticket.implementationStatus = .notApproved
        ticket.branchName = nil
        ticket.worktreePath = nil
        ticket.implementationReportPath = nil
        ticket.implementationError = nil
    }

    static func markAnalysisRunning(ticket: inout Ticket) throws {
        guard ticket.analysisStatus == .pending else {
            throw JiraCodexError.workflow(
                "Analysis for \(ticket.key) is \(ticket.analysisStatus.rawValue), not pending."
            )
        }
        ticket.analysisStatus = .running
        ticket.analysisError = nil
    }

    static func markImplementationRunning(
        ticket: inout Ticket,
        branchName: String,
        worktreePath: String,
        reportPath: String
    ) throws {
        guard ticket.implementationStatus != .running else {
            throw JiraCodexError.workflow(
                "Implementation is already running for \(ticket.key)."
            )
        }
        ticket.implementationStatus = .running
        ticket.branchName = branchName
        ticket.worktreePath = worktreePath
        ticket.implementationReportPath = reportPath
        ticket.implementationError = nil
    }

    static func recoverInterruptedJobs(ticket: inout Ticket) {
        if ticket.analysisStatus == .running {
            ticket.analysisStatus = .pending
            ticket.analysisError = "The app stopped during analysis; the job can be retried."
        }
        if ticket.implementationStatus == .running {
            ticket.implementationStatus = .failed
            ticket.implementationError =
                "The app stopped during implementation. Review the worktree before retrying."
        }
    }

    private static func resetForNewAssignment(
        ticket: inout Ticket,
        autoAnalyze: Bool
    ) {
        ticket.notificationSent = false
        ticket.analysisStatus = autoAnalyze ? .pending : .notRequested
        ticket.analyzedUpdatedAt = nil
        ticket.analysisRequirementsFingerprint = nil
        ticket.analyzedRepositoryCommit = nil
        ticket.analysisReportPath = nil
        ticket.codexThreadID = nil
        ticket.analysisError = nil
        ticket.implementationStatus = .notApproved
        ticket.branchName = nil
        ticket.worktreePath = nil
        ticket.implementationReportPath = nil
        ticket.implementationError = nil
    }
}

private enum MySQLRuntime {
    static let eventLoopGroup = MultiThreadedEventLoopGroup._makePerpetualGroup(
        threadNamePrefix: "jira-codex-mysql",
        numberOfThreads: 1
    )
}

private final class AsyncMutex: @unchecked Sendable {
    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isLocked {
                waiters.append(continuation)
                lock.unlock()
            } else {
                isLocked = true
                lock.unlock()
                continuation.resume()
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            isLocked = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

private extension MySQLData {
    static func optionalString(_ value: String?) -> MySQLData {
        value.map(MySQLData.init(string:)) ?? .null
    }
}

private extension MySQLRow {
    func string(_ column: String, fallback: String = "") -> String {
        self.column(column)?.string ?? fallback
    }

    func optionalString(_ column: String) -> String? {
        guard let data = self.column(column), data.type != .null else {
            return nil
        }
        return data.string
    }

    func double(_ column: String) -> Double {
        self.column(column)?.double ?? 0
    }

    func bool(_ column: String) -> Bool {
        self.column(column)?.bool ?? false
    }
}
