import JiraCodexCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            TicketSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 400)
        } detail: {
            if let ticket = model.selectedTicket {
                TicketDetail(model: model, ticket: ticket)
            } else {
                ContentUnavailableView(
                    "No Jira Tickets",
                    systemImage: "checklist",
                    description: Text(
                        model.isConfigured
                            ? "Check Jira to load tickets assigned to you."
                            : "Open Settings to connect Jira and choose a repository."
                    )
                )
            }
        }
        .toolbar {
            ToolbarItemGroup {
                if model.isPolling {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    Task { await model.pollNow() }
                } label: {
                    Label("Check Jira", systemImage: "arrow.clockwise")
                }
                .disabled(model.isPolling || !model.isConfigured)

                Button {
                    model.showProcessCenter()
                } label: {
                    Label(
                        processButtonLabel,
                        systemImage: "waveform.path.ecg"
                    )
                }

                SettingsLink {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let message = model.statusMessage {
                HStack(spacing: 8) {
                    if
                        model.isPolling
                            || !model.runningAnalysisKeys.isEmpty
                            || !model.runningImplementationKeys.isEmpty
                    {
                        ProgressView().controlSize(.small)
                    }
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal)
                .frame(height: 34)
                .background(.bar)
            }
        }
        .alert(
            "Jira Codex",
            isPresented: Binding(
                get: { model.presentedError != nil },
                set: { if !$0 { model.clearError() } }
            )
        ) {
            Button("OK") { model.clearError() }
        } message: {
            Text(model.presentedError ?? "")
        }
        .sheet(isPresented: $model.isProcessCenterPresented) {
            ProcessCenterView(model: model)
                .frame(minWidth: 920, minHeight: 620)
        }
    }

    private var processButtonLabel: String {
        let active = model.managedProcesses.filter(\.state.isActive).count
        return active == 0 ? "Processes" : "Processes (\(active))"
    }
}

private struct TicketSidebar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List(selection: $model.selectedTicketKey) {
            if !model.isConfigured {
                Label("Setup required", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            ForEach(model.tickets) { ticket in
                TicketRow(ticket: ticket)
                    .tag(ticket.key)
            }
        }
        .navigationTitle("Assigned Tickets")
        .overlay {
            if model.tickets.isEmpty && model.isConfigured {
                ContentUnavailableView.search(text: "")
            }
        }
    }
}

private struct TicketRow: View {
    let ticket: Ticket

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(ticket.key)
                    .font(.headline.monospaced())
                Spacer()
                StatusDot(ticket: ticket)
            }
            Text(ticket.summary)
                .font(.subheadline)
                .lineLimit(2)
            HStack {
                Text(ticket.status)
                if !ticket.currentlyAssigned {
                    Text("No longer assigned")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct StatusDot: View {
    let ticket: Ticket

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .help(label)
    }

    private var color: Color {
        if ticket.implementationStatus == .completed { return .green }
        if ticket.implementationStatus == .running { return .blue }
        switch ticket.analysisStatus {
        case .completed: return .mint
        case .running, .pending: return .blue
        case .failed, .stale: return .orange
        case .notRequested: return .secondary
        }
    }

    private var label: String {
        if ticket.implementationStatus != .notApproved {
            return "Implementation: \(ticket.implementationStatus.rawValue)"
        }
        return "Analysis: \(ticket.analysisStatus.rawValue)"
    }
}

private struct TicketDetail: View {
    @ObservedObject var model: AppModel
    let ticket: Ticket
    @State private var confirmApproval = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                Divider()
                workflow
                if let error = analysisErrorMessage {
                    ErrorCard(title: "Analysis issue", message: error)
                }
                if let error = ticket.implementationError {
                    ErrorCard(title: "Implementation issue", message: error)
                }
                metadata
            }
            .padding(28)
            .frame(maxWidth: 860, alignment: .leading)
        }
        .navigationTitle(ticket.key)
        .confirmationDialog(
            "Implement \(ticket.key)?",
            isPresented: $confirmApproval,
            titleVisibility: .visible
        ) {
            Button("Start Implementation") {
                model.approve(ticket)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "This creates a branch named \(ticket.key) and an isolated worktree, then "
                    + "resumes Codex with "
                    + "write access inside that worktree. It will not push, merge, deploy, or modify Jira."
            )
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(ticket.key)
                    .font(.largeTitle.bold().monospaced())
                Text(ticket.status)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                Spacer()
                Button("Open in Jira") {
                    model.openJira(ticket)
                }
            }
            Text(ticket.summary)
                .font(.title2)
        }
    }

    private var workflow: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Workflow")
                .font(.title2.bold())

            WorkflowStep(
                number: 1,
                title: "Read-only analysis",
                status: analysisLabel,
                color: analysisColor
            ) {
                if let process = model.activeProcess(issueKey: ticket.key, kind: .analysis) {
                    Button("Live Log") {
                        model.showProcessCenter(selecting: process)
                    }
                    Button("Stop", role: .destructive) {
                        model.stopProcess(process)
                    }
                }
                if ticket.analysisStatus == .completed || ticket.analysisStatus == .stale {
                    Button("Open Plan") {
                        model.openPath(ticket.analysisReportPath)
                    }
                    Button("Reanalyze") {
                        model.analyze(ticket, force: true)
                    }
                    .disabled(
                        model.runningAnalysisKeys.contains(ticket.key)
                            || model.runningImplementationKeys.contains(ticket.key)
                    )
                } else {
                    Button(ticket.analysisStatus == .failed ? "Retry Analysis" : "Analyze") {
                        model.analyze(ticket, force: ticket.analysisStatus == .failed)
                    }
                    .disabled(
                        model.runningAnalysisKeys.contains(ticket.key)
                            || model.runningImplementationKeys.contains(ticket.key)
                            || ticket.analysisStatus == .running
                    )
                }
            }

            WorkflowStep(
                number: 2,
                title: "Local approval",
                status: implementationLabel,
                color: implementationColor
            ) {
                if
                    let process = model.activeProcess(
                        issueKey: ticket.key,
                        kind: .implementation
                    )
                {
                    Button("Live Log") {
                        model.showProcessCenter(selecting: process)
                    }
                    Button("Stop", role: .destructive) {
                        model.stopProcess(process)
                    }
                }
                if ticket.implementationStatus == .completed {
                    Button("Open Implementation Report") {
                        model.openPath(ticket.implementationReportPath)
                    }
                    Button("Reveal Worktree") {
                        model.revealPath(ticket.worktreePath)
                    }
                } else {
                    Button("Approve & Implement") {
                        confirmApproval = true
                    }
                    .disabled(
                        ticket.analysisStatus != .completed
                            || model.runningAnalysisKeys.contains(ticket.key)
                            || model.runningImplementationKeys.contains(ticket.key)
                            || !ticket.currentlyAssigned
                    )
                    if let worktree = ticket.worktreePath {
                        Button("Reveal Worktree") {
                            model.revealPath(worktree)
                        }
                    }
                }
            }
        }
    }

    private var metadata: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Local State")
                .font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                MetadataRow(
                    label: "Jira updated",
                    value: formattedJiraTimestamp(ticket.jiraUpdatedAt)
                )
                MetadataRow(
                    label: "Analyzed at",
                    value: ticket.analyzedUpdatedAt.map(formattedJiraTimestamp) ?? "Not analyzed"
                )
                MetadataRow(
                    label: "Repository commit",
                    value: ticket.analyzedRepositoryCommit.map { String($0.prefix(12)) } ?? "—"
                )
                MetadataRow(label: "Branch", value: ticket.branchName ?? "—")
                MetadataRow(label: "Worktree", value: ticket.worktreePath ?? "—")
                MetadataRow(label: "Codex thread", value: ticket.codexThreadID ?? "—")
            }
            .font(.callout)
            .textSelection(.enabled)
        }
    }

    private var analysisLabel: String {
        switch ticket.analysisStatus {
        case .notRequested: return "Not analyzed"
        case .pending: return "Queued"
        case .running: return "Running"
        case .completed: return "Plan ready"
        case .failed: return "Failed"
        case .stale:
            if ticket.analysisRequirementsFingerprint == nil {
                return "Reanalyze once — requirements baseline missing"
            }
            return "Requirements changed — reanalysis required"
        }
    }

    private var analysisErrorMessage: String? {
        if ticket.analysisStatus == .stale,
            ticket.analysisRequirementsFingerprint == nil
        {
            return "This plan predates requirements-aware tracking. Reanalyze once to create "
                + "a baseline; future status-only Jira changes will not invalidate the plan."
        }
        return ticket.analysisError
    }

    private var analysisColor: Color {
        switch ticket.analysisStatus {
        case .completed: return .green
        case .running, .pending: return .blue
        case .failed, .stale: return .orange
        case .notRequested: return .secondary
        }
    }

    private var implementationLabel: String {
        switch ticket.implementationStatus {
        case .notApproved: return "Waiting for your approval"
        case .running: return "Codex is implementing"
        case .completed: return "Ready for review"
        case .failed: return "Failed — inspect the worktree"
        }
    }

    private var implementationColor: Color {
        switch ticket.implementationStatus {
        case .completed: return .green
        case .running: return .blue
        case .failed: return .orange
        case .notApproved: return .secondary
        }
    }
}

private struct ProcessCenterView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmStopAll = false

    private var selectedProcess: ManagedProcessSnapshot? {
        model.managedProcesses.first { $0.id == model.selectedProcessID }
    }

    private var activeCount: Int {
        model.managedProcesses.filter(\.state.isActive).count
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selectedProcessID) {
                if !model.managedProcesses.isEmpty {
                    Section("Created by Jira Codex · Current Session") {
                        ForEach(model.managedProcesses) { process in
                            ManagedProcessRow(process: process)
                                .tag(process.id)
                        }
                    }
                    Section {
                        Text(
                            "This list contains every Codex child process launched by this "
                                + "Jira Codex app session. ChatGPT sandbox and other Codex "
                                + "sessions are not owned by this app and are never stopped here."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Processes")
            .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 360)
            .overlay {
                if model.managedProcesses.isEmpty {
                    ContentUnavailableView(
                        "No Codex Processes",
                        systemImage: "waveform.path.ecg",
                        description: Text(
                            "Every analysis and implementation process launched in this app "
                                + "session appears here. ChatGPT sandbox processes are separate."
                        )
                    )
                }
            }
        } detail: {
            if let selectedProcess {
                ManagedProcessDetail(model: model, process: selectedProcess)
            } else {
                ContentUnavailableView(
                    "Select a Process",
                    systemImage: "doc.text.magnifyingglass"
                )
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Clear Finished") {
                    model.clearFinishedProcesses()
                }
                .disabled(!model.managedProcesses.contains { !$0.state.isActive })

                Button("Stop All", role: .destructive) {
                    confirmStopAll = true
                }
                .disabled(activeCount == 0)

                Button("Done") {
                    dismiss()
                }
            }
        }
        .confirmationDialog(
            "Stop all Jira Codex processes?",
            isPresented: $confirmStopAll,
            titleVisibility: .visible
        ) {
            Button("Stop \(activeCount) Process\(activeCount == 1 ? "" : "es")", role: .destructive) {
                model.stopAllProcesses()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Only analysis and implementation processes launched by Jira Codex are stopped. "
                    + "Unrelated Codex sessions remain untouched."
            )
        }
    }
}

private struct ManagedProcessRow: View {
    let process: ManagedProcessSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(process.issueKey)
                    .font(.headline.monospaced())
                Spacer()
                Circle()
                    .fill(processStateColor(process.state))
                    .frame(width: 8, height: 8)
            }
            Text(process.kind.displayName)
                .font(.subheadline)
            HStack {
                Text(process.state.rawValue.capitalized)
                Text(verbatim: "PID \(process.pid)")
                if !process.state.isActive {
                    Text("· Verified exited")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

private struct ManagedProcessDetail: View {
    enum DisplayMode: String, CaseIterable {
        case readable = "Readable"
        case raw = "Raw"
    }

    @ObservedObject var model: AppModel
    let process: ManagedProcessSnapshot
    @State private var mode: DisplayMode = .readable
    @State private var log = CodexLogContent(entries: [], rawText: "")

    var body: some View {
        VStack(spacing: 0) {
            processHeader
            Divider()
            Picker("Log format", selection: $mode) {
                ForEach(DisplayMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
            .padding(12)

            if mode == .readable {
                readableLog
            } else {
                rawLog
            }
        }
        .task(id: process.id) {
            while !Task.isCancelled {
                let outputPath = process.standardOutputPath
                let errorPath = process.standardErrorPath
                log = await Task.detached(priority: .utility) {
                    CodexLogReader.read(
                        standardOutputPath: outputPath,
                        standardErrorPath: errorPath
                    )
                }.value
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    break
                }
            }
        }
    }

    private var processHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(process.issueKey) · \(process.kind.displayName)")
                    .font(.title2.bold())
                if process.state.isActive {
                    Text(process.state.rawValue.capitalized)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(processStateColor(process.state))
                } else {
                    Label("Verified exited", systemImage: "checkmark.shield.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(processStateColor(process.state))
                }
                Spacer()
                if process.state.isActive {
                    Button("Stop", role: .destructive) {
                        model.stopProcess(process)
                    }
                }
            }

            HStack(spacing: 18) {
                Label {
                    Text(verbatim: "PID \(process.pid)")
                } icon: {
                    Image(systemName: "number")
                }
                Label(durationLabel, systemImage: "clock")
                Text(process.executablePath)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(process.executablePath)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 18) {
                Label(
                    "Started \(formattedLocalTimestamp(process.startedAt))",
                    systemImage: "play.circle"
                )
                if let finishedAt = process.finishedAt {
                    Label(
                        "Exited \(formattedLocalTimestamp(finishedAt))",
                        systemImage: "stop.circle"
                    )
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Button("Reveal Event Log") {
                    model.revealPath(process.standardOutputPath)
                }
                Button("Reveal Diagnostics") {
                    model.revealPath(process.standardErrorPath)
                }
                Spacer()
                if let exitCode = process.exitCode {
                    Text(verbatim: "Exit code \(exitCode)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(18)
    }

    private var readableLog: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if log.entries.isEmpty {
                        ContentUnavailableView(
                            process.state.isActive ? "Waiting for Codex Output" : "No Log Output",
                            systemImage: "ellipsis.bubble",
                            description: Text(
                                process.state.isActive
                                    ? "The activity feed updates automatically."
                                    : "Open the raw log or diagnostics for more information."
                            )
                        )
                        .frame(maxWidth: .infinity, minHeight: 360)
                    } else {
                        ForEach(log.entries) { entry in
                            ReadableLogRow(entry: entry)
                                .id(entry.id)
                            Divider()
                        }
                    }
                }
                .padding(.horizontal, 18)
            }
            .onChange(of: log.entries.count) {
                if let last = log.entries.last {
                    withAnimation {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
    }

    private var rawLog: some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                Text(log.rawText.isEmpty ? "Waiting for raw output…" : log.rawText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .id("raw-end")
            }
            .onChange(of: log.rawText.count) {
                proxy.scrollTo("raw-end", anchor: .bottom)
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
        }
    }

    private var durationLabel: String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: process.duration) ?? "0s"
    }
}

private struct ReadableLogRow: View {
    let entry: CodexLogEntry

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.title)
                    .font(.callout.weight(.semibold))
                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .font(
                            entry.title.contains("Command")
                                ? .system(.caption, design: .monospaced)
                                : .caption
                        )
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 11)
    }

    private var symbol: String {
        switch entry.level {
        case .progress: return "arrow.right.circle"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .detail: return "text.bubble"
        }
    }

    private var color: Color {
        switch entry.level {
        case .progress: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        case .detail: return .secondary
        }
    }
}

private func processStateColor(_ state: ManagedProcessState) -> Color {
    switch state {
    case .running: return .blue
    case .stopping: return .orange
    case .completed: return .green
    case .failed: return .red
    case .cancelled: return .secondary
    }
}

private func formattedJiraTimestamp(_ value: String?) -> String {
    guard let value, !value.isEmpty else { return "Unknown" }
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    let formats = [
        "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
        "yyyy-MM-dd'T'HH:mm:ssZ",
        "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
        "yyyy-MM-dd'T'HH:mm:ssXXXXX",
    ]
    for format in formats {
        parser.dateFormat = format
        if let date = parser.date(from: value) {
            return formattedLocalTimestamp(date)
        }
    }
    return value
}

private func formattedLocalTimestamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.timeZone = .current
    formatter.dateFormat = "d MMM yyyy, HH:mm:ss z"
    return formatter.string(from: date)
}

private struct WorkflowStep<Actions: View>: View {
    let number: Int
    let title: String
    let status: String
    let color: Color
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text("\(number)")
                .font(.headline)
                .frame(width: 30, height: 30)
                .background(color.opacity(0.18), in: Circle())
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title).font(.headline)
                    Text(status)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(color)
                }
                HStack {
                    actions
                }
            }
        }
    }
}

private struct MetadataRow: View {
    let label: String
    let value: String

    var body: some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(value)
                .font(value.contains("/") || label == "Codex thread" ? .system(.callout, design: .monospaced) : .callout)
        }
    }
}

private struct ErrorCard: View {
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
        }
        .foregroundStyle(.orange)
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSection(title: "Jira Cloud", systemImage: "cloud") {
                        SettingsRow("Site URL") {
                            TextField(
                                "https://company.atlassian.net",
                                text: $model.settings.jiraBaseURL
                            )
                        }
                        SettingsRow("Atlassian email") {
                            TextField("name@company.com", text: $model.settings.jiraEmail)
                        }
                        SettingsRow("API token") {
                            SecureField("Stored in macOS Keychain", text: $model.tokenDraft)
                        }
                        SettingsRow("JQL", alignment: .top) {
                            TextField(
                                "Assigned-ticket query",
                                text: $model.settings.jiraJQL,
                                axis: .vertical
                            )
                            .lineLimit(2...4)
                        }
                    }

                    SettingsSection(title: "MySQL", systemImage: "cylinder.split.1x2") {
                        SettingsRow("Server") {
                            HStack(spacing: 8) {
                                TextField("127.0.0.1", text: $model.settings.databaseHost)
                                Text(":")
                                    .foregroundStyle(.secondary)
                                TextField(
                                    "3306",
                                    value: $model.settings.databasePort,
                                    format: .number
                                )
                                .frame(width: 90)
                            }
                        }
                        SettingsRow("Database") {
                            TextField("jira_codex", text: $model.settings.databaseName)
                        }
                        SettingsRow("Username") {
                            TextField("jira_codex", text: $model.settings.databaseUsername)
                        }
                        SettingsRow("Password") {
                            SecureField(
                                "Stored in macOS Keychain",
                                text: $model.databasePasswordDraft
                            )
                        }
                        SettingsRow("Encrypted connection") {
                            Toggle("Use TLS", isOn: $model.settings.databaseUseTLS)
                                .toggleStyle(.switch)
                        }
                        Text(
                            "For local Docker, use 127.0.0.1:3306 with TLS off. "
                                + "Enable TLS when your cloud database requires it."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    SettingsSection(title: "Repository & Codex", systemImage: "terminal") {
                        SettingsRow("Repository") {
                            PathField(
                                placeholder: "Absolute repository path",
                                text: $model.settings.repositoryPath,
                                choose: model.chooseRepository
                            )
                        }
                        SettingsRow("Default branch") {
                            TextField("main", text: $model.settings.defaultBranch)
                        }
                        SettingsRow("Codex CLI") {
                            VStack(alignment: .leading, spacing: 5) {
                                PathField(
                                    placeholder: "codex or absolute path",
                                    text: $model.settings.codexExecutable,
                                    choose: model.chooseCodexExecutable
                                )
                                if let resolved = model.resolvedCodexExecutable {
                                    Text("Resolved to \(resolved)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                } else {
                                    Text("Codex CLI not found")
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                        SettingsRow("Git") {
                            Toggle(
                                "Fetch origin before implementation",
                                isOn: $model.settings.fetchBeforeImplementation
                            )
                            .toggleStyle(.switch)
                        }
                    }

                    SettingsSection(title: "Storage", systemImage: "folder") {
                        SettingsRow("Worktrees") {
                            PathField(
                                placeholder: "Worktrees directory",
                                text: $model.settings.worktreesPath,
                                choose: model.chooseWorktreesDirectory
                            )
                        }
                        SettingsRow("Reports") {
                            PathField(
                                placeholder: "Reports directory",
                                text: $model.settings.reportsPath,
                                choose: model.chooseReportsDirectory
                            )
                        }
                        SettingsRow("Logs") {
                            PathField(
                                placeholder: "Logs directory",
                                text: $model.settings.logsPath,
                                choose: model.chooseLogsDirectory
                            )
                        }
                    }

                    SettingsSection(title: "Automation", systemImage: "gearshape.2") {
                        SettingsRow("Polling interval") {
                            HStack {
                                TextField(
                                    "Seconds",
                                    value: $model.settings.pollIntervalSeconds,
                                    format: .number
                                )
                                .frame(width: 90)
                                Text("seconds")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        SettingsRow("New assignments") {
                            Toggle(
                                "Analyze automatically",
                                isOn: $model.settings.autoAnalyze
                            )
                            .toggleStyle(.switch)
                        }
                        SettingsRow("First sync") {
                            Toggle(
                                "Process existing tickets",
                                isOn: $model.settings.notifyOnInitialSync
                            )
                            .toggleStyle(.switch)
                        }
                        SettingsRow("Startup") {
                            Toggle(
                                "Launch Jira Codex at login",
                                isOn: Binding(
                                    get: { model.launchAtLogin },
                                    set: { model.updateLaunchAtLogin($0) }
                                )
                            )
                            .toggleStyle(.switch)
                        }
                    }

                    if let error = model.presentedError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .padding(.horizontal, 2)
                    }
                }
                .padding(24)
            }

            Divider()
            HStack {
                Text(
                    "Jira and MySQL passwords are stored in macOS Keychain."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button {
                    Task {
                        if await model.saveSettings() {
                            dismiss()
                        }
                    }
                } label: {
                    if model.isSavingSettings {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Connecting…")
                        }
                    } else {
                        Text("Save")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSaveSettings)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .textFieldStyle(.roundedBorder)
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder let content: Content

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(title, systemImage: systemImage)
                .font(.headline)
        }
    }
}

private struct SettingsRow<Content: View>: View {
    let title: String
    let alignment: VerticalAlignment
    @ViewBuilder let content: Content

    init(
        _ title: String,
        alignment: VerticalAlignment = .center,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.alignment = alignment
        self.content = content()
    }

    var body: some View {
        HStack(alignment: alignment, spacing: 14) {
            Text(title)
                .frame(width: 145, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct PathField: View {
    let placeholder: String
    @Binding var text: String
    let choose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: $text)
                .multilineTextAlignment(.leading)
            Button("Choose…", action: choose)
        }
    }
}
