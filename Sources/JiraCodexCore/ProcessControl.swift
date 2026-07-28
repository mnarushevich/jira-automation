import Darwin
import Foundation

public enum ManagedProcessKind: String, Codable, CaseIterable, Sendable {
    case analysis
    case implementation

    public var displayName: String {
        switch self {
        case .analysis: return "Analysis"
        case .implementation: return "Implementation"
        }
    }
}

public enum ManagedProcessState: String, Codable, Sendable {
    case running
    case stopping
    case completed
    case failed
    case cancelled

    public var isActive: Bool {
        self == .running || self == .stopping
    }
}

public struct ProcessTrackingContext: Sendable {
    public let issueKey: String
    public let kind: ManagedProcessKind
    public let standardOutputURL: URL
    public let standardErrorURL: URL

    public init(
        issueKey: String,
        kind: ManagedProcessKind,
        standardOutputURL: URL,
        standardErrorURL: URL
    ) {
        self.issueKey = issueKey
        self.kind = kind
        self.standardOutputURL = standardOutputURL
        self.standardErrorURL = standardErrorURL
    }
}

public struct ManagedProcessSnapshot: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let pid: Int32
    public let issueKey: String
    public let kind: ManagedProcessKind
    public let executablePath: String
    public let standardOutputPath: String
    public let standardErrorPath: String
    public let startedAt: Date
    public var finishedAt: Date?
    public var state: ManagedProcessState
    public var exitCode: Int32?
    public var failureMessage: String?

    public var duration: TimeInterval {
        (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }
}

/// Tracks only Codex processes launched by Jira Codex. It never targets unrelated Codex sessions.
public final class ProcessSupervisor: @unchecked Sendable {
    public static let shared = ProcessSupervisor()

    private struct Entry {
        var snapshot: ManagedProcessSnapshot
        let process: Process
        var stopRequested = false
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    private init() {}

    public func snapshots() -> [ManagedProcessSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values
            .map(\.snapshot)
            .sorted {
                if $0.state.isActive != $1.state.isActive {
                    return $0.state.isActive && !$1.state.isActive
                }
                return $0.startedAt > $1.startedAt
            }
    }

    @discardableResult
    public func stop(id: UUID) -> Bool {
        lock.lock()
        guard var entry = entries[id], entry.snapshot.state.isActive else {
            lock.unlock()
            return false
        }
        entry.stopRequested = true
        entry.snapshot.state = .stopping
        entries[id] = entry
        let process = entry.process
        lock.unlock()

        Self.signalTree(rootPID: process.processIdentifier, signal: SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            guard process.isRunning else { return }
            Self.signalTree(rootPID: process.processIdentifier, signal: SIGKILL)
        }
        return true
    }

    @discardableResult
    public func stopAll() -> Int {
        let identifiers: [UUID]
        lock.lock()
        identifiers = entries.values
            .filter { $0.snapshot.state.isActive }
            .map(\.snapshot.id)
        lock.unlock()
        return identifiers.reduce(into: 0) { count, id in
            if stop(id: id) {
                count += 1
            }
        }
    }

    /// Used during application termination so the app does not leave an owned child behind.
    public func stopAllAndWait(gracePeriod: TimeInterval = 3) {
        let processes: [Process]
        lock.lock()
        processes = entries.values
            .filter { $0.snapshot.state.isActive }
            .map(\.process)
        lock.unlock()
        _ = stopAll()

        let gracefulDeadline = Date().addingTimeInterval(gracePeriod)
        while processes.contains(where: \.isRunning), Date() < gracefulDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        for process in processes where process.isRunning {
            Self.signalTree(rootPID: process.processIdentifier, signal: SIGKILL)
        }
        let forcedDeadline = Date().addingTimeInterval(1)
        while processes.contains(where: \.isRunning), Date() < forcedDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    public func clearFinished() {
        lock.lock()
        entries = entries.filter { $0.value.snapshot.state.isActive }
        lock.unlock()
    }

    func register(
        process: Process,
        executablePath: String,
        context: ProcessTrackingContext
    ) -> UUID {
        let id = UUID()
        let snapshot = ManagedProcessSnapshot(
            id: id,
            pid: process.processIdentifier,
            issueKey: context.issueKey,
            kind: context.kind,
            executablePath: executablePath,
            standardOutputPath: context.standardOutputURL.path,
            standardErrorPath: context.standardErrorURL.path,
            startedAt: Date(),
            state: .running
        )
        lock.lock()
        entries[id] = Entry(snapshot: snapshot, process: process)
        lock.unlock()
        return id
    }

    @discardableResult
    func finish(
        id: UUID,
        exitCode: Int32?,
        failureMessage: String? = nil
    ) -> ManagedProcessState {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[id] else {
            return .failed
        }
        guard !entry.process.isRunning else {
            entry.snapshot.state = .stopping
            entry.snapshot.failureMessage =
                "Stop was requested, but macOS has not confirmed that the process exited."
            entries[id] = entry
            return .stopping
        }
        let state: ManagedProcessState
        if entry.stopRequested {
            state = .cancelled
        } else if exitCode == 0, failureMessage == nil {
            state = .completed
        } else {
            state = .failed
        }
        entry.snapshot.state = state
        entry.snapshot.finishedAt = Date()
        entry.snapshot.exitCode = exitCode
        entry.snapshot.failureMessage = failureMessage
        entries[id] = entry
        return state
    }

    private static func signalTree(rootPID: Int32, signal: Int32) {
        let descendants = descendantPIDs(rootPID: rootPID)
        for pid in descendants.reversed() {
            _ = Darwin.kill(pid, signal)
        }
        _ = Darwin.kill(rootPID, signal)
    }

    private static func descendantPIDs(rootPID: Int32) -> [Int32] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        process.waitUntilExit()
        guard
            process.terminationStatus == 0,
            let data = try? pipe.fileHandleForReading.readToEnd(),
            let text = String(data: data, encoding: .utf8)
        else {
            return []
        }

        var children: [Int32: [Int32]] = [:]
        for line in text.split(separator: "\n") {
            let values = line.split(whereSeparator: \.isWhitespace)
            guard
                values.count == 2,
                let pid = Int32(values[0]),
                let parent = Int32(values[1])
            else {
                continue
            }
            children[parent, default: []].append(pid)
        }

        var result: [Int32] = []
        var pending = children[rootPID] ?? []
        while let pid = pending.popLast() {
            result.append(pid)
            pending.append(contentsOf: children[pid] ?? [])
        }
        return result
    }
}

public enum CodexLogLevel: String, Sendable {
    case progress
    case success
    case warning
    case error
    case detail
}

public struct CodexLogEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let level: CodexLogLevel
    public let title: String
    public let detail: String?

    public init(id: String, level: CodexLogLevel, title: String, detail: String? = nil) {
        self.id = id
        self.level = level
        self.title = title
        self.detail = detail
    }
}

public struct CodexLogContent: Equatable, Sendable {
    public let entries: [CodexLogEntry]
    public let rawText: String

    public init(entries: [CodexLogEntry], rawText: String) {
        self.entries = entries
        self.rawText = rawText
    }
}

public enum CodexLogReader {
    public static func read(
        standardOutputPath: String,
        standardErrorPath: String,
        maximumBytes: Int = 2_000_000
    ) -> CodexLogContent {
        let output = readTail(path: standardOutputPath, maximumBytes: maximumBytes)
        let stderr = readTail(path: standardErrorPath, maximumBytes: maximumBytes)
        var entries: [CodexLogEntry] = []

        for (index, line) in output.split(separator: "\n").enumerated() {
            guard
                let data = line.data(using: .utf8),
                let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                entries.append(
                    CodexLogEntry(
                        id: "output-\(index)",
                        level: .detail,
                        title: String(line)
                    )
                )
                continue
            }
            entries.append(readableEntry(payload: payload, index: index))
        }

        for (index, line) in stderr.split(separator: "\n").enumerated() {
            let message = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { continue }
            entries.append(
                CodexLogEntry(
                    id: "stderr-\(index)-\(message.hashValue)",
                    level: .error,
                    title: "Codex diagnostic",
                    detail: limited(message)
                )
            )
        }

        let raw = [
            output.isEmpty ? nil : "=== Codex events ===\n\(output)",
            stderr.isEmpty ? nil : "=== Codex diagnostics ===\n\(stderr)",
        ]
        .compactMap { $0 }
        .joined(separator: "\n\n")
        return CodexLogContent(entries: entries, rawText: raw)
    }

    private static func readableEntry(
        payload: [String: Any],
        index: Int
    ) -> CodexLogEntry {
        let type = payload["type"] as? String ?? "event"
        let item = payload["item"] as? [String: Any]
        let id = "\(index)-\(type)-\(item?["id"] as? String ?? "")"

        switch type {
        case "thread.started":
            return CodexLogEntry(
                id: id,
                level: .progress,
                title: "Codex session started",
                detail: payload["thread_id"] as? String
            )
        case "turn.started":
            return CodexLogEntry(id: id, level: .progress, title: "Working on the ticket")
        case "turn.completed":
            return CodexLogEntry(id: id, level: .success, title: "Codex turn completed")
        case "turn.failed":
            return CodexLogEntry(
                id: id,
                level: .error,
                title: "Codex turn failed",
                detail: detail(from: payload)
            )
        case "error":
            return CodexLogEntry(
                id: id,
                level: .error,
                title: "Codex error",
                detail: detail(from: payload)
            )
        case "item.started":
            return itemEntry(id: id, item: item, completed: false)
        case "item.completed":
            return itemEntry(id: id, item: item, completed: true)
        default:
            return CodexLogEntry(
                id: id,
                level: .detail,
                title: type.replacingOccurrences(of: ".", with: " ").capitalized,
                detail: detail(from: payload)
            )
        }
    }

    private static func itemEntry(
        id: String,
        item: [String: Any]?,
        completed: Bool
    ) -> CodexLogEntry {
        let type = item?["type"] as? String ?? "activity"
        switch type {
        case "reasoning":
            return CodexLogEntry(
                id: id,
                level: .detail,
                title: completed ? "Reasoning completed" : "Reasoning",
                detail: text(from: item)
            )
        case "agent_message":
            return CodexLogEntry(
                id: id,
                level: completed ? .success : .progress,
                title: "Codex message",
                detail: text(from: item)
            )
        case "command_execution":
            let command = item?["command"] as? String
                ?? (item?["command"] as? [String])?.joined(separator: " ")
            let exitCode = item?["exit_code"].map { String(describing: $0) }
            return CodexLogEntry(
                id: id,
                level: completed && exitCode != nil && exitCode != "0" ? .warning : .progress,
                title: completed ? "Command finished" : "Running command",
                detail: limited(
                    [
                        command,
                        exitCode.map { "Exit code: \($0)" },
                        item?["aggregated_output"] as? String,
                    ]
                    .compactMap { $0 }
                    .joined(separator: "\n")
                )
            )
        case "file_change":
            return CodexLogEntry(
                id: id,
                level: completed ? .success : .progress,
                title: completed ? "File changes completed" : "Changing files",
                detail: detail(from: item)
            )
        case "mcp_tool_call":
            let server = item?["server"] as? String
            let tool = item?["tool"] as? String
            return CodexLogEntry(
                id: id,
                level: .progress,
                title: completed ? "Tool call completed" : "Using tool",
                detail: [server, tool].compactMap { $0 }.joined(separator: " · ")
            )
        case "web_search":
            return CodexLogEntry(
                id: id,
                level: .progress,
                title: completed ? "Web search completed" : "Searching the web",
                detail: item?["query"] as? String
            )
        case "todo_list":
            return CodexLogEntry(
                id: id,
                level: .detail,
                title: "Plan updated",
                detail: detail(from: item)
            )
        default:
            return CodexLogEntry(
                id: id,
                level: .detail,
                title: type.replacingOccurrences(of: "_", with: " ").capitalized,
                detail: detail(from: item)
            )
        }
    }

    private static func text(from payload: [String: Any]?) -> String? {
        guard let payload else { return nil }
        if let text = payload["text"] as? String {
            return limited(text)
        }
        if let content = payload["content"] as? String {
            return limited(content)
        }
        return nil
    }

    private static func detail(from payload: [String: Any]?) -> String? {
        guard
            let payload,
            let data = try? JSONSerialization.data(
                withJSONObject: payload,
                options: [.sortedKeys]
            ),
            let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return limited(text)
    }

    private static func limited(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 4_000 else { return trimmed }
        return String(trimmed.prefix(4_000)) + "\n…"
    }

    private static func readTail(path: String, maximumBytes: Int) -> String {
        guard
            let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        else {
            return ""
        }
        defer { try? handle.close() }
        let length = (try? handle.seekToEnd()) ?? 0
        let start = length > UInt64(maximumBytes) ? length - UInt64(maximumBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
