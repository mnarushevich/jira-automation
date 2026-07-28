import AppKit
import JiraCodexCore
import ServiceManagement
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var tickets: [Ticket] = []
    @Published var selectedTicketKey: String?
    @Published var settings: AppSettings
    @Published var tokenDraft: String
    @Published var databasePasswordDraft: String
    @Published var isPolling = false
    @Published var isSavingSettings = false
    @Published var runningAnalysisKeys = Set<String>()
    @Published var runningImplementationKey: String?
    @Published var managedProcesses: [ManagedProcessSnapshot] = []
    @Published var isProcessCenterPresented = false
    @Published var selectedProcessID: UUID?
    @Published var lastPollAt: Date?
    @Published var statusMessage: String?
    @Published var presentedError: String?
    @Published var launchAtLogin = false

    private let settingsStore = SettingsStore()
    private let keychain = KeychainStore()
    private var store: (any TicketStoring)?
    private var service: AutomationService?
    private var pollingTask: Task<Void, Never>?
    private var analysisQueue: [(key: String, force: Bool)] = []
    private var analysisWorker: Task<Void, Never>?
    private var processMonitorTask: Task<Void, Never>?
    private var hasStarted = false

    init() {
        var loadedSettings = settingsStore.load()
        loadedSettings.populateDefaultStoragePaths()
        settings = loadedSettings
        tokenDraft = (try? keychain.jiraToken()) ?? ""
        databasePasswordDraft = (try? keychain.databasePassword()) ?? ""
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var isConfigured: Bool {
        settings.isComplete
            && !tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !databasePasswordDraft.isEmpty
            && service != nil
    }

    var canSaveSettings: Bool {
        settings.isComplete
            && !tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !databasePasswordDraft.isEmpty
            && !isSavingSettings
    }

    var resolvedCodexExecutable: String? {
        ProcessRunner.resolvedExecutablePath(settings.codexExecutable)
    }

    var selectedTicket: Ticket? {
        tickets.first { $0.key == selectedTicketKey }
    }

    var menuBarSymbol: String {
        if presentedError != nil {
            return "exclamationmark.triangle"
        }
        if isPolling || !runningAnalysisKeys.isEmpty || runningImplementationKey != nil {
            return "arrow.trianglehead.2.clockwise.rotate.90"
        }
        return "checklist"
    }

    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        startProcessMonitoring()
        await NativeNotifier().requestAuthorization()

        if settings.isComplete,
            !tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !databasePasswordDraft.isEmpty
        {
            do {
                try await configureBackend(
                    settings: settings,
                    databasePassword: databasePasswordDraft
                )
                try await store?.recoverInterruptedJobs()
                await reloadTickets()
                startPollingLoop()
                await pollNow()
                enqueuePendingAnalyses()
            } catch {
                presentedError = error.localizedDescription
            }
        }
    }

    /// Saves only after the configured MySQL server and storage directories have been validated.
    /// The caller uses the return value to dismiss Settings after a successful save.
    func saveSettings() async -> Bool {
        guard canSaveSettings else {
            presentedError =
                "Complete Jira, MySQL, repository, and storage settings before saving."
            return false
        }
        guard resolvedCodexExecutable != nil else {
            presentedError =
                "Codex CLI “\(settings.codexExecutable)” was not found. "
                + "Choose the executable’s absolute path in Settings."
            return false
        }

        isSavingSettings = true
        statusMessage = "Connecting to MySQL and validating settings…"
        pollingTask?.cancel()
        defer { isSavingSettings = false }

        do {
            let candidate = TicketStore(
                configuration: settings.mysqlConfiguration,
                password: databasePasswordDraft
            )
            do {
                try await candidate.prepare()
                let paths = try ApplicationPaths.from(settings: settings)
                let candidateService = AutomationService(store: candidate, paths: paths)

                try settingsStore.save(settings)
                try keychain.setJiraToken(tokenDraft)
                try keychain.setDatabasePassword(databasePasswordDraft)

                if let oldStore = store {
                    await oldStore.close()
                }
                store = candidate
                service = candidateService
            } catch {
                await candidate.close()
                throw error
            }

            try await store?.recoverInterruptedJobs()
            await reloadTickets()
            statusMessage = "Settings saved. MySQL connection is ready."
            presentedError = nil
            startPollingLoop()
            return true
        } catch {
            statusMessage = nil
            presentedError = error.localizedDescription
            startPollingLoop()
            return false
        }
    }

    func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            presentedError =
                "Launch at Login requires the packaged app to be installed in Applications. "
                + error.localizedDescription
        }
    }

    func pollNow() async {
        guard !isPolling, let service, isConfigured else { return }
        isPolling = true
        statusMessage = "Checking Jira…"
        defer { isPolling = false }
        do {
            let result = try await service.poll(settings: settings, token: tokenDraft)
            lastPollAt = Date()
            statusMessage = result.newAssignments.isEmpty
                ? "Checked \(result.issuesFound) assigned ticket(s)."
                : "Found \(result.newAssignments.count) new assignment(s)."
            presentedError = nil
            await reloadTickets()
            for key in result.analysisKeys {
                enqueueAnalysis(key: key, force: false)
            }
        } catch {
            statusMessage = nil
            presentedError = error.localizedDescription
        }
    }

    func analyze(_ ticket: Ticket, force: Bool) {
        enqueueAnalysis(key: ticket.key, force: force)
    }

    func activeProcess(
        issueKey: String,
        kind: ManagedProcessKind
    ) -> ManagedProcessSnapshot? {
        managedProcesses.first {
            $0.issueKey == issueKey && $0.kind == kind && $0.state.isActive
        }
    }

    func showProcessCenter(selecting process: ManagedProcessSnapshot? = nil) {
        selectedProcessID = process?.id ?? selectedProcessID
        isProcessCenterPresented = true
    }

    func stopProcess(_ process: ManagedProcessSnapshot) {
        if ProcessSupervisor.shared.stop(id: process.id) {
            statusMessage = "Stopping \(process.kind.displayName.lowercased()) for "
                + "\(process.issueKey)…"
        }
        refreshProcesses()
    }

    func stopAllProcesses() {
        let count = ProcessSupervisor.shared.stopAll()
        if count > 0 {
            statusMessage = "Stopping \(count) Jira Codex process\(count == 1 ? "" : "es")…"
        }
        refreshProcesses()
    }

    func clearFinishedProcesses() {
        ProcessSupervisor.shared.clearFinished()
        refreshProcesses()
    }

    func approve(_ ticket: Ticket) {
        guard runningImplementationKey == nil, let service else { return }
        runningImplementationKey = ticket.key
        statusMessage = "Implementing \(ticket.key) in an isolated worktree…"
        Task {
            do {
                let report = try await service.approve(
                    issueKey: ticket.key,
                    settings: settings,
                    token: tokenDraft
                )
                statusMessage = "Implementation completed: \(report.lastPathComponent)"
                presentedError = nil
            } catch {
                handleWorkflowError(error)
            }
            runningImplementationKey = nil
            await reloadTickets()
        }
    }

    func reloadTickets() async {
        guard let store else { return }
        do {
            tickets = try await store.tickets()
            if selectedTicketKey == nil {
                selectedTicketKey = tickets.first?.key
            }
        } catch {
            presentedError = error.localizedDescription
        }
    }

    func openJira(_ ticket: Ticket) {
        guard let url = URL(string: "\(settings.normalizedBaseURL)/browse/\(ticket.key)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func openPath(_ path: String?) {
        guard let path, FileManager.default.fileExists(atPath: path) else {
            presentedError = "The local file or folder no longer exists."
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func revealPath(_ path: String?) {
        guard let path, FileManager.default.fileExists(atPath: path) else {
            presentedError = "The local file or folder no longer exists."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func chooseRepository() {
        chooseDirectory(title: "Choose Git Repository") {
            settings.repositoryPath = $0
        }
    }

    func chooseWorktreesDirectory() {
        chooseDirectory(title: "Choose Worktrees Directory") {
            settings.worktreesPath = $0
        }
    }

    func chooseReportsDirectory() {
        chooseDirectory(title: "Choose Reports Directory") {
            settings.reportsPath = $0
        }
    }

    func chooseLogsDirectory() {
        chooseDirectory(title: "Choose Logs Directory") {
            settings.logsPath = $0
        }
    }

    func chooseCodexExecutable() {
        let panel = NSOpenPanel()
        panel.title = "Choose Codex CLI"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            settings.codexExecutable = panel.url?.standardizedFileURL.path ?? "codex"
        }
    }

    func clearError() {
        presentedError = nil
    }

    private func configureBackend(
        settings: AppSettings,
        databasePassword: String
    ) async throws {
        let candidate = TicketStore(
            configuration: settings.mysqlConfiguration,
            password: databasePassword
        )
        do {
            try await candidate.prepare()
            let paths = try ApplicationPaths.from(settings: settings)
            let candidateService = AutomationService(store: candidate, paths: paths)
            if let oldStore = store {
                await oldStore.close()
            }
            store = candidate
            service = candidateService
        } catch {
            await candidate.close()
            throw error
        }
    }

    private func chooseDirectory(title: String, update: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            update(url.standardizedFileURL.path)
        }
    }

    private func enqueuePendingAnalyses() {
        for ticket in tickets where ticket.analysisStatus == .pending {
            enqueueAnalysis(key: ticket.key, force: false)
        }
    }

    private func enqueueAnalysis(key: String, force: Bool) {
        guard
            !runningAnalysisKeys.contains(key),
            !analysisQueue.contains(where: { $0.key == key })
        else {
            return
        }
        analysisQueue.append((key, force))
        startAnalysisWorkerIfNeeded()
    }

    private func startAnalysisWorkerIfNeeded() {
        guard analysisWorker == nil else { return }
        analysisWorker = Task {
            while !analysisQueue.isEmpty {
                let job = analysisQueue.removeFirst()
                guard let service else { break }
                runningAnalysisKeys.insert(job.key)
                statusMessage = "Analyzing \(job.key)…"
                do {
                    let report = try await service.analyze(
                        issueKey: job.key,
                        force: job.force,
                        settings: settings,
                        token: tokenDraft
                    )
                    statusMessage = "Analysis ready: \(report.lastPathComponent)"
                    presentedError = nil
                } catch {
                    handleWorkflowError(error)
                }
                runningAnalysisKeys.remove(job.key)
                await reloadTickets()
            }
            analysisWorker = nil
        }
    }

    private func startPollingLoop() {
        pollingTask?.cancel()
        guard isConfigured else { return }
        let interval = max(settings.pollIntervalSeconds, 15)
        pollingTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                await pollNow()
            }
        }
    }

    private func startProcessMonitoring() {
        processMonitorTask?.cancel()
        refreshProcesses()
        processMonitorTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    break
                }
                refreshProcesses()
            }
        }
    }

    private func refreshProcesses() {
        managedProcesses = ProcessSupervisor.shared.snapshots()
        if
            selectedProcessID == nil
                || !managedProcesses.contains(where: { $0.id == selectedProcessID })
        {
            selectedProcessID = managedProcesses.first?.id
        }
    }

    private func handleWorkflowError(_ error: Error) {
        if error.localizedDescription.localizedCaseInsensitiveContains("stopped by the user") {
            statusMessage = error.localizedDescription
            presentedError = nil
        } else {
            statusMessage = nil
            presentedError = error.localizedDescription
        }
    }
}
