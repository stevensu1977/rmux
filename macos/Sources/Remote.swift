import Foundation

struct Session: Decodable, Identifiable {
    let id: String
    let name: String
    let attachedClients: Int
    let windows: [Window]

    enum CodingKeys: String, CodingKey {
        case id, name, windows
        case attachedClients = "attached_clients"
    }

    var focusedWindow: Window? {
        windows.first { $0.active && !$0.panes.isEmpty } ?? windows.first { !$0.panes.isEmpty }
    }

    var focusedPane: Pane? {
        focusedWindow?.panes.first(where: \.active) ?? focusedWindow?.panes.first
    }

    var paneCount: Int { windows.reduce(0) { $0 + $1.panes.count } }

    var program: SessionProgram {
        SessionProgram(command: focusedPane?.command ?? "", windowName: focusedWindow?.name ?? "")
    }
}

enum SessionProgram: Equatable {
    case claude, codex, node
    case other(String)

    init(command: String, windowName: String) {
        let executable = (command.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).lastPathComponent
        let name = executable.lowercased()
        if name == "claude" { self = .claude; return }
        if name == "codex" { self = .codex; return }
        // Node and shells can host an assistant. Use the tmux window name as a
        // display hint only; attaching and previewing always use the real IDs.
        if ["", "node", "nodejs", "bun", "deno", "sh", "bash", "zsh", "fish"].contains(name) {
            let words = windowName.lowercased().split { !$0.isLetter && !$0.isNumber }
            if words.contains("claude") { self = .claude; return }
            if words.contains("codex") { self = .codex; return }
        }
        self = ["node", "nodejs"].contains(name) ? .node : .other(executable)
    }

    var label: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .node: return "Node"
        case .other(let command): return command.isEmpty ? "Terminal" : command
        }
    }
}

struct Window: Decodable, Identifiable {
    let id: String
    let index: Int
    let name: String
    let active: Bool
    let panes: [Pane]
}

struct Pane: Decodable, Identifiable {
    let id: String
    let index: Int
    let active: Bool
    let command: String
    let cwd: String
    let pid: Int

    var label: String { command.isEmpty ? id : "\(command) · \(id)" }
}

enum Remote {
    static let executable = Bundle.main.url(forAuxiliaryExecutable: "rmux")

    static func tree(profile: HostProfile) async throws -> [Session] {
        try await JSONDecoder().decode([Session].self, from: query(profile: profile, ["tree", "--json"]))
    }

    static func preview(profile: HostProfile, pane: String) async throws -> String {
        let data = try await query(profile: profile, ["preview", pane])
        return String(decoding: data, as: UTF8.self)
    }

    static func terminalCommand(host: String, arguments: [String]) -> String? {
        terminalCommand(profile: HostProfile(name: host, destination: host), arguments: arguments)
    }

    static func terminalCommand(profile: HostProfile, arguments: [String]) -> String? {
        guard let executable else { return nil }
        let arguments = [executable.path] + profile.arguments + arguments
        // libghostty's macOS launcher applies its own exec to this command.
        return arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
    }

    static func query(profile: HostProfile, _ arguments: [String]) async throws -> Data {
        guard let executable else { throw QueryError("The bundled rmux executable is missing.") }
        let process = QueryProcess(executable: executable, arguments: profile.arguments + ["--batch"] + arguments)
        return try await withTaskCancellationHandler {
            try await process.run()
        } onCancel: {
            process.cancel()
        }
    }

    static func transfer(profile: HostProfile, arguments: [String],
                         progress: @escaping @Sendable (TransferEvent) -> Void) async throws -> TransferEvent {
        guard let executable else { throw QueryError("The bundled rmux executable is missing.") }
        let process = QueryProcess(executable: executable, arguments: profile.arguments + ["--batch", "files"] + arguments)
        let data = try await withTaskCancellationHandler {
            try await process.run(progress: progress)
        } onCancel: {
            process.cancel()
        }
        guard let complete = try? JSONDecoder().decode(TransferEvent.self, from: data),
              complete.event == "complete", complete.sha256 != nil else {
            throw QueryError("The transfer ended without a verified completion result.")
        }
        return complete
    }

    static func forward(profile: HostProfile, rule: ForwardRule,
                        event: @escaping @Sendable (ForwardEvent) -> Void) async throws {
        guard let executable else { throw QueryError("The bundled rmux executable is missing.") }
        let process = QueryProcess(executable: executable, arguments: profile.arguments + ["--batch"] + rule.arguments)
        _ = try await withTaskCancellationHandler {
            try await process.run(lines: { data in
                if let update = try? JSONDecoder().decode(ForwardEvent.self, from: data) { event(update) }
            })
        } onCancel: { process.cancel() }
    }
}

private struct QueryError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

private final class QueryProcess: @unchecked Sendable {
    private let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var cancelled = false

    init(executable: URL, arguments: [String]) {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
    }

    private func launch() throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try process.run()
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if process.isRunning { process.terminate() }
    }

    func run(progress: (@Sendable (TransferEvent) -> Void)? = nil,
             lines: (@Sendable (Data) -> Void)? = nil) async throws -> Data {
        try launch()
        let output = Task.detached { () -> Data in
            guard progress != nil || lines != nil else { return self.stdout.fileHandleForReading.readDataToEndOfFile() }
            var pending = Data()
            var complete = Data()
            while let chunk = try? self.stdout.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline]
                    lines?(Data(line))
                    if let event = try? JSONDecoder().decode(TransferEvent.self, from: Data(line)) {
                        if event.event == "complete" { complete = Data(line) }
                        progress?(event)
                    }
                    pending.removeSubrange(...newline)
                }
                if pending.count > 1_048_576 { self.cancel(); break }
            }
            return complete
        }
        let errors = Task.detached {
            // A forwarding can run for hours. Drain diagnostics without retaining
            // an unbounded history of failed SSH connections.
            var tail = Data()
            while let chunk = try? self.stderr.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                tail.append(chunk)
                if tail.count > 65536 { tail.removeFirst(tail.count - 65536) }
            }
            return tail
        }
        let data = await output.value
        let diagnostic = await errors.value
        process.waitUntilExit()
        try Task.checkCancellation()
        if process.terminationStatus != 0 {
            let message = String(decoding: diagnostic, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw QueryError(message.isEmpty ? "The remote command exited with status \(process.terminationStatus)." : message)
        }
        return data
    }
}
