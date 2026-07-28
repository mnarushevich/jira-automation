import Foundation
import Testing
@testable import JiraCodexCore

@Suite("Ticket persistence")
struct TicketStoreTests {
    @Test func initialSyncIsSilentAndLaterAssignmentIsQueued() async throws {
        let fixture = StoreFixture()
        let first = JiraIssueSummary.fixture(key: "PROJ-1", updatedAt: "2026-01-01")

        let baseline = try await fixture.store.synchronize(
            [first],
            notifyOnInitialSync: false,
            autoAnalyze: true
        )

        #expect(baseline.newAssignments.isEmpty)
        #expect(try await fixture.store.ticket(key: "PROJ-1")?.analysisStatus == .notRequested)

        let second = JiraIssueSummary.fixture(key: "PROJ-2", updatedAt: "2026-01-02")
        let next = try await fixture.store.synchronize(
            [first, second],
            notifyOnInitialSync: false,
            autoAnalyze: true
        )

        #expect(next.newAssignments.map(\.key) == ["PROJ-2"])
        #expect(next.analysisKeys == ["PROJ-2"])
        #expect(try await fixture.store.pendingNotificationTickets().map(\.key) == ["PROJ-2"])
    }

    @Test func statusOnlyChangeKeepsCompletedAnalysisCurrent() async throws {
        let fixture = StoreFixture()
        let issue = JiraIssueSummary.fixture(key: "PROJ-7", updatedAt: "v1")
        let details = JiraIssueDetails.fixture(key: "PROJ-7", updatedAt: "v1")
        _ = try await fixture.store.synchronize(
            [issue],
            notifyOnInitialSync: true,
            autoAnalyze: true
        )
        try await fixture.store.requestAnalysis(key: "PROJ-7", force: false)
        try await fixture.store.markAnalysisRunning(key: "PROJ-7")
        try await fixture.store.markAnalysisCompleted(
            key: "PROJ-7",
            analyzedUpdatedAt: "v1",
            requirementsFingerprint: JiraRequirementFingerprint.make(details),
            repositoryCommit: "abc123",
            reportPath: "/tmp/analysis.md",
            threadID: "thread-1"
        )

        _ = try await fixture.store.synchronize(
            [
                JiraIssueSummary(
                    id: "PROJ-7",
                    key: "PROJ-7",
                    summary: "Summary for PROJ-7",
                    status: "In Review",
                    statusCategory: "indeterminate",
                    assigneeAccountID: "me",
                    updatedAt: "v2"
                ),
            ],
            notifyOnInitialSync: true,
            autoAnalyze: true
        )
        try await fixture.store.upsert(
            details: .fixture(key: "PROJ-7", status: "In Review", updatedAt: "v2")
        )

        let ticket = try await fixture.store.ticket(key: "PROJ-7")
        #expect(ticket?.analysisStatus == .completed)
        #expect(ticket?.analysisError == nil)
    }

    @Test func requirementChangeMarksCompletedAnalysisStale() async throws {
        let details = JiraIssueDetails.fixture(key: "PROJ-8", updatedAt: "v1")
        let ticket = Ticket(
            key: details.key,
            jiraID: details.id,
            summary: details.summary,
            status: details.status,
            statusCategory: details.statusCategory,
            assigneeAccountID: details.assigneeAccountID,
            jiraUpdatedAt: details.updatedAt,
            analysisStatus: .completed,
            analyzedUpdatedAt: details.updatedAt,
            analysisRequirementsFingerprint: JiraRequirementFingerprint.make(details)
        )
        let store = MemoryTicketStore(tickets: [ticket])
        try await store.upsert(
            details: .fixture(
                key: "PROJ-8",
                description: "A materially different requirement",
                updatedAt: "v2"
            )
        )

        let changed = try await store.ticket(key: "PROJ-8")
        #expect(changed?.analysisStatus == .stale)
        #expect(changed?.analysisError == "Jira requirements changed after analysis.")
    }

    @Test func interruptedJobsRecoverToSafeStates() async throws {
        let fixture = StoreFixture()
        _ = try await fixture.store.synchronize(
            [.fixture(key: "PROJ-9", updatedAt: "v1")],
            notifyOnInitialSync: true,
            autoAnalyze: true
        )
        try await fixture.store.requestAnalysis(key: "PROJ-9", force: false)
        try await fixture.store.markAnalysisRunning(key: "PROJ-9")

        try await fixture.store.recoverInterruptedJobs()

        let recovered = try await fixture.store.ticket(key: "PROJ-9")
        #expect(recovered?.analysisStatus == .pending)
        #expect(recovered?.analysisError?.contains("stopped") == true)
    }
}

private extension JiraIssueDetails {
    static func fixture(
        key: String,
        description: String = "Original requirement",
        status: String = "To Do",
        updatedAt: String
    ) -> JiraIssueDetails {
        JiraIssueDetails(
            id: key,
            key: key,
            summary: "Summary for \(key)",
            descriptionMarkdown: description,
            status: status,
            statusCategory: status == "To Do" ? "new" : "indeterminate",
            issueType: "Task",
            priority: "Medium",
            assigneeAccountID: "me",
            labels: ["native"],
            updatedAt: updatedAt
        )
    }
}

private struct StoreFixture {
    let store = MemoryTicketStore()

    init() {}
}

private extension JiraIssueSummary {
    static func fixture(key: String, updatedAt: String) -> JiraIssueSummary {
        JiraIssueSummary(
            id: key,
            key: key,
            summary: "Summary for \(key)",
            status: "To Do",
            statusCategory: "new",
            assigneeAccountID: "me",
            updatedAt: updatedAt
        )
    }
}
