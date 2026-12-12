import Foundation

struct Session: Decodable, Identifiable {
    let id: String
    let name: String
    let windows: [Window]
}

struct Window: Decodable, Identifiable {
    let index: Int
    let name: String
    let panes: [Pane]

    var id: Int { index }
}

struct Pane: Decodable, Identifiable {
    let id: String
    let command: String
    let cwd: String

    var label: String { command.isEmpty ? id : "\(command) · \(id)" }
}

enum Remote {
    static let executable = Bundle.main.url(forAuxiliaryExecutable: "rmux")

    static func tree(host: String) async throws -> [Session] {
        try await JSONDecoder().decode([Session].self, from: query(host: host, ["tree", "--json"]))
    }

    static func preview(host: String, pane: String) async throws -> String {
        let data = try await query(host: host, ["preview", pane])
        return String(decoding: data, as: UTF8.self)
    }

    static func terminalCommand(host: String, arguments: [String]) -> String? {
        guard let executable else { return nil }
        let arguments = [executable.path, "--host", host] + arguments
        // libghostty's macOS launcher applies its own exec to this command.
        return arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
    }

    private static func query(host: String, _ arguments: [String]) async throws -> Data {
        guard let executable else { throw QueryError("The bundled rmux executable is missing.") }
        let process = QueryProcess(executable: executable, arguments: ["--host", host, "--batch"] + arguments)
        return try await withTaskCancellationHandler {
            try await process.run()
        } onCancel: {
            process.cancel()
        }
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

    func run() async throws -> Data {
        try launch()
        let output = Task.detached { self.stdout.fileHandleForReading.readDataToEndOfFile() }
        let errors = Task.detached { self.stderr.fileHandleForReading.readDataToEndOfFile() }
        let data = await output.value
        let diagnostic = await errors.value
        process.waitUntilExit()
        try Task.checkCancellation()
        if process.terminationStatus != 0 {
            let message = String(decoding: diagnostic, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw QueryError(message.isEmpty ? "The SSH command exited with status \(process.terminationStatus)." : message)
        }
        return data
    }
}
