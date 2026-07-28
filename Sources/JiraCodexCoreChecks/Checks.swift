import Darwin
import Foundation
import JiraCodexCore

@main
struct CoreChecks {
    private static var failures: [String] = []

    static func main() async {
        checkADF()
        checkSafetyHelpers()
        checkSettingsMigration()
        await checkProcessRunner()
        await checkProcessControl()
        await checkPersistence()
        await checkGitWorktree()

        if failures.isEmpty {
            print(
                "Core checks passed (ADF, safety, process execution, ticket state, Git worktree)."
            )
        } else {
            for failure in failures {
                fputs("FAIL: \(failure)\n", stderr)
            }
            exit(1)
        }
    }

    private static func checkADF() {
        let adf: [String: Any] = [
            "type": "doc",
            "content": [
                [
                    "type": "heading",
                    "attrs": ["level": 2],
                    "content": [["type": "text", "text": "Plan"]],
                ],
                [
                    "type": "paragraph",
                    "content": [
                        [
                            "type": "text",
                            "text": "safe",
                            "marks": [["type": "strong"]],
                        ],
                    ],
                ],
            ],
        ]
        let markdown = ADFConverter.markdown(from: adf)
        expect(markdown.contains("## Plan"), "ADF heading conversion")
        expect(markdown.contains("**safe**"), "ADF mark conversion")
    }

    private static func checkSafetyHelpers() {
        expect(
            GitWorktreeManager.branchName(
                issueKey: "PROJ-1",
                summary: "Native macOS automation!"
            ) == "codex/PROJ-1-native-macos-automation",
            "safe branch generation"
        )
        do {
            _ = try validateIssueKey("../PROJ-1")
            failures.append("unsafe Jira key was accepted")
        } catch {
            // Expected.
        }
        do {
            let thread = try CodexRunner.threadID(
                fromJSONL: #"{"type":"thread.started","thread_id":"thread-1"}"#
            )
            expect(thread == "thread-1", "Codex thread parsing")
        } catch {
            failures.append("Codex thread parsing threw: \(error.localizedDescription)")
        }
    }

    private static func checkSettingsMigration() {
        do {
            var settings = try JSONDecoder().decode(
                AppSettings.self,
                from: Data(
                    """
                    {
                      "jiraBaseURL": "https://example.atlassian.net",
                      "jiraEmail": "developer@example.com",
                      "repositoryPath": "/tmp/repository"
                    }
                    """.utf8
                )
            )
            settings.populateDefaultStoragePaths()
            expect(settings.databaseHost == "127.0.0.1", "legacy settings MySQL default")
            expect(settings.databasePort == 3306, "legacy settings MySQL port")
            expect(settings.worktreesPath.hasPrefix("/"), "default worktree path")
            expect(settings.reportsPath.hasPrefix("/"), "default reports path")
            expect(settings.logsPath.hasPrefix("/"), "default logs path")

            let encoded = try JSONEncoder().encode(settings)
            let roundTrip = try JSONDecoder().decode(AppSettings.self, from: encoded)
            expect(roundTrip == settings, "settings encode/decode round trip")
        } catch {
            failures.append("Settings migration check threw: \(error.localizedDescription)")
        }
    }

    private static func checkProcessRunner() async {
        do {
            expect(
                ProcessRunner.resolvedExecutablePath("git")?.hasSuffix("/git") == true,
                "GUI environment executable resolution"
            )
            let result = try await ProcessRunner().run(
                executable: "/usr/bin/printf",
                arguments: ["native"],
                currentDirectory: nil
            )
            expect(result.exitCode == 0, "process exit code")
            expect(result.standardOutput == "native", "process output capture")

            if ProcessRunner.resolvedExecutablePath("codex") != nil {
                let codex = try await ProcessRunner().run(
                    executable: "codex",
                    arguments: ["--version"],
                    currentDirectory: nil
                )
                expect(codex.exitCode == 0, "Codex CLI GUI-path execution")
                expect(codex.standardOutput.contains("codex"), "Codex CLI version output")
            }
        } catch {
            failures.append("process runner threw: \(error.localizedDescription)")
        }
    }

    private static func checkProcessControl() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JiraCodexProcessChecks-\(UUID().uuidString)")
        let events = directory.appendingPathComponent("analysis.jsonl")
        let diagnostics = directory.appendingPathComponent("analysis.stderr.log")
        defer {
            ProcessSupervisor.shared.clearFinished()
            try? FileManager.default.removeItem(at: directory)
        }

        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            let sample = """
            {"type":"thread.started","thread_id":"thread-1"}
            {"type":"item.started","item":{"id":"1","type":"command_execution","command":"swift test"}}
            {"type":"item.completed","item":{"id":"1","type":"command_execution","command":"swift test","exit_code":0,"aggregated_output":"Passed"}}
            """
            try Data(sample.utf8).write(to: events)
            try Data().write(to: diagnostics)
            let readable = CodexLogReader.read(
                standardOutputPath: events.path,
                standardErrorPath: diagnostics.path
            )
            expect(
                readable.entries.contains { $0.title == "Running command" },
                "readable live log parsing"
            )

            let task = Task {
                try await ProcessRunner().run(
                    executable: "/bin/sleep",
                    arguments: ["30"],
                    currentDirectory: nil,
                    timeout: 35,
                    standardOutputURL: events,
                    standardErrorURL: diagnostics,
                    tracking: ProcessTrackingContext(
                        issueKey: "CHECK-1",
                        kind: .analysis,
                        standardOutputURL: events,
                        standardErrorURL: diagnostics
                    )
                )
            }
            var tracked: ManagedProcessSnapshot?
            for _ in 0..<50 {
                tracked = ProcessSupervisor.shared.snapshots().first {
                    $0.issueKey == "CHECK-1" && $0.state.isActive
                }
                if tracked != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard let tracked else {
                failures.append("tracked process did not appear")
                task.cancel()
                return
            }
            expect(ProcessSupervisor.shared.stop(id: tracked.id), "stop tracked process")
            _ = try? await task.value
            let stopped = ProcessSupervisor.shared.snapshots().first { $0.id == tracked.id }
            expect(stopped?.state == .cancelled, "tracked process cancellation state")
        } catch {
            failures.append("Process control check threw: \(error.localizedDescription)")
        }
    }

    private static func checkPersistence() async {
        do {
            let store = MemoryTicketStore()
            let initial = JiraIssueSummary(
                id: "1",
                key: "PROJ-1",
                summary: "Initial",
                status: "To Do",
                statusCategory: "new",
                assigneeAccountID: "me",
                updatedAt: "v1"
            )
            let baseline = try await store.synchronize(
                [initial],
                notifyOnInitialSync: false,
                autoAnalyze: true
            )
            expect(baseline.newAssignments.isEmpty, "silent initial sync")

            let later = JiraIssueSummary(
                id: "2",
                key: "PROJ-2",
                summary: "Later",
                status: "To Do",
                statusCategory: "new",
                assigneeAccountID: "me",
                updatedAt: "v1"
            )
            let next = try await store.synchronize(
                [initial, later],
                notifyOnInitialSync: false,
                autoAnalyze: true
            )
            expect(next.analysisKeys == ["PROJ-2"], "new assignment analysis queue")
            let pendingKeys = try await store.pendingNotificationTickets().map(\.key)
            expect(
                pendingKeys == ["PROJ-2"],
                "durable pending notification"
            )

            let originalDetails = JiraIssueDetails(
                id: "2",
                key: "PROJ-2",
                summary: "Later",
                descriptionMarkdown: "Implement the requested behavior.",
                status: "To Do",
                statusCategory: "new",
                issueType: "Task",
                priority: "Medium",
                assigneeAccountID: "me",
                labels: [],
                updatedAt: "v1"
            )
            try await store.markAnalysisRunning(key: "PROJ-2")
            try await store.markAnalysisCompleted(
                key: "PROJ-2",
                analyzedUpdatedAt: "v1",
                requirementsFingerprint: JiraRequirementFingerprint.make(originalDetails),
                repositoryCommit: "abc123",
                reportPath: "/tmp/analysis.md",
                threadID: "thread-1"
            )
            var statusOnly = originalDetails
            statusOnly = JiraIssueDetails(
                id: statusOnly.id,
                key: statusOnly.key,
                summary: statusOnly.summary,
                descriptionMarkdown: statusOnly.descriptionMarkdown,
                status: "In Review",
                statusCategory: "indeterminate",
                issueType: statusOnly.issueType,
                priority: statusOnly.priority,
                assigneeAccountID: statusOnly.assigneeAccountID,
                labels: statusOnly.labels,
                updatedAt: "v2"
            )
            try await store.upsert(details: statusOnly)
            let statusOnlyTicket = try await store.ticket(key: "PROJ-2")
            expect(
                statusOnlyTicket?.analysisStatus == .completed,
                "status-only Jira change preserves analysis"
            )
            let changedRequirements = JiraIssueDetails(
                id: statusOnly.id,
                key: statusOnly.key,
                summary: statusOnly.summary,
                descriptionMarkdown: "Implement different behavior.",
                status: statusOnly.status,
                statusCategory: statusOnly.statusCategory,
                issueType: statusOnly.issueType,
                priority: statusOnly.priority,
                assigneeAccountID: statusOnly.assigneeAccountID,
                labels: statusOnly.labels,
                updatedAt: "v3"
            )
            try await store.upsert(details: changedRequirements)
            let requirementsChangedTicket = try await store.ticket(key: "PROJ-2")
            expect(
                requirementsChangedTicket?.analysisStatus == .stale,
                "requirements change invalidates analysis"
            )
        } catch {
            failures.append("Ticket state check threw: \(error.localizedDescription)")
        }
    }

    private static func checkGitWorktree() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("JiraCodexGitChecks-\(UUID().uuidString)", isDirectory: true)
        let repository = directory.appendingPathComponent("repository", isDirectory: true)
        let worktrees = directory.appendingPathComponent("worktrees", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runner = ProcessRunner()

        do {
            try FileManager.default.createDirectory(
                at: repository,
                withIntermediateDirectories: true
            )
            _ = try await runner.run(
                executable: "/usr/bin/git",
                arguments: ["init", "-b", "main", repository.path],
                currentDirectory: directory
            )
            _ = try await runner.run(
                executable: "/usr/bin/git",
                arguments: ["-C", repository.path, "config", "user.email", "checks@example.com"],
                currentDirectory: directory
            )
            _ = try await runner.run(
                executable: "/usr/bin/git",
                arguments: ["-C", repository.path, "config", "user.name", "Core Checks"],
                currentDirectory: directory
            )
            try Data("native\n".utf8).write(
                to: repository.appendingPathComponent("README.md")
            )
            _ = try await runner.run(
                executable: "/usr/bin/git",
                arguments: ["-C", repository.path, "add", "README.md"],
                currentDirectory: directory
            )
            _ = try await runner.run(
                executable: "/usr/bin/git",
                arguments: ["-C", repository.path, "commit", "-m", "initial"],
                currentDirectory: directory
            )

            let manager = GitWorktreeManager(
                repositoryURL: repository,
                worktreesRoot: worktrees,
                defaultBranch: "main",
                fetchBeforeImplementation: false,
                runner: runner
            )
            let commit = try await manager.repositoryCommit()
            let worktree = try await manager.prepare(
                issueKey: "PROJ-3",
                summary: "Native workflow",
                expectedBaseCommit: commit
            )
            expect(
                worktree.branchName == "codex/PROJ-3-native-workflow",
                "Git worktree branch"
            )
            expect(
                FileManager.default.fileExists(
                    atPath: worktree.url.appendingPathComponent(".git").path
                ),
                "Git worktree creation"
            )
            try await manager.verify(worktree: worktree)
        } catch {
            failures.append("Git worktree check threw: \(error.localizedDescription)")
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
        if !condition() {
            failures.append(name)
        }
    }
}
