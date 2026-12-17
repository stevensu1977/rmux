import AppKit
import Foundation

struct ForwardRule: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var hostID: UUID
    var localPort = 8080
    var remoteHost = "127.0.0.1"
    var remotePort = 8080

    var title: String { name.isEmpty ? "\(localPort) → \(remotePort)" : name }
    var isValid: Bool {
        (1...65535).contains(localPort) && (1...65535).contains(remotePort)
            && !remoteHost.isEmpty && remoteHost.utf8.count <= 253
            && remoteHost.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [45, 46, 58, 95, 37].contains($0)
            }
    }
    var arguments: [String] {
        ["forward", "--local-port", "\(localPort)", "--remote-host", remoteHost, "--remote-port", "\(remotePort)"]
    }
    var endpoint: String { "127.0.0.1:\(localPort)" }
    var destination: String { "\(remoteHost.contains(":") ? "[\(remoteHost)]" : remoteHost):\(remotePort)" }
}

struct ForwardEvent: Decodable, Sendable {
    let event: String
    let localPort: Int
    let active: Int
    let message: String?
    enum CodingKeys: String, CodingKey { case event, active, message; case localPort = "local_port" }
}

struct ForwardState {
    enum Phase: String { case stopped = "Stopped", starting = "Starting", listening = "Listening", stopping = "Stopping", failed = "Failed" }
    var phase: Phase = .stopped
    var active = 0
    var error: String?
    var running: Bool { [.starting, .listening, .stopping].contains(phase) }
}

@MainActor
final class ForwardingStore: ObservableObject {
    typealias Runner = (HostProfile, ForwardRule, @escaping @Sendable (ForwardEvent) -> Void) async throws -> Void
    static let live = NSHashTable<ForwardingStore>.weakObjects()
    static let shared = ForwardingStore()
    @Published private(set) var rules: [ForwardRule] = []
    @Published private(set) var states: [UUID: ForwardState] = [:]
    private let defaults: UserDefaults
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: UUID] = [:]
    private let runner: Runner
    var hasTasks: Bool { !tasks.isEmpty }

    init(defaults: UserDefaults = .standard, runner: @escaping Runner = { try await Remote.forward(profile: $0, rule: $1, event: $2) }) {
        self.defaults = defaults
        self.runner = runner
        if let data = defaults.data(forKey: "portForwardRules"),
           let saved = try? JSONDecoder().decode([ForwardRule].self, from: data) {
            rules = saved.filter(\.isValid)
        }
        Self.live.add(self)
    }

    func save(_ input: ForwardRule) {
        var rule = input
        rule.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.remoteHost = rule.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rule.isValid, tasks[rule.id] == nil else { return }
        if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule }
        else { rules.append(rule) }
        persist()
    }

    func remove(_ id: UUID) {
        guard tasks[id] == nil else { return }
        rules.removeAll { $0.id == id }; states[id] = nil; persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: "portForwardRules") }
    }

    func start(_ rule: ForwardRule, profile: HostProfile?) {
        guard tasks[rule.id] == nil, rule.isValid else { return }
        guard let profile, profile.id == rule.hostID else {
            states[rule.id] = ForwardState(phase: .failed, error: "The host was removed. Edit this forwarding and choose a host.")
            return
        }
        if rules.contains(where: { $0.id != rule.id && $0.localPort == rule.localPort && states[$0.id]?.running == true }) {
            states[rule.id] = ForwardState(phase: .failed, error: "Another forwarding is already using local port \(rule.localPort).")
            return
        }
        states[rule.id] = ForwardState(phase: .starting)
        let generation = UUID()
        generations[rule.id] = generation
        let run = runner
        tasks[rule.id] = Task { [weak self] in
            do {
                try await run(profile, rule) { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self, self.tasks[rule.id] != nil,
                              self.generations[rule.id] == generation,
                              self.states[rule.id]?.phase != .stopping else { return }
                        var state = self.states[rule.id] ?? ForwardState()
                        state.active = update.active
                        if update.event == "listening" { state.phase = .listening }
                        if update.event == "connection_error" { state.error = update.message }
                        if update.event == "connections" && update.active == 0 { state.error = nil }
                        if update.event == "stopped" { state.phase = .stopped }
                        self.states[rule.id] = state
                    }
                }
                self?.states[rule.id] = ForwardState()
            } catch {
                self?.states[rule.id] = Task.isCancelled
                    ? ForwardState() : ForwardState(phase: .failed, error: error.localizedDescription)
            }
            self?.tasks[rule.id] = nil
        }
    }

    func stop(_ id: UUID) {
        guard let task = tasks[id] else { return }
        states[id]?.phase = .stopping
        task.cancel()
    }
    func stopAll() { for id in tasks.keys { stop(id) } }
}

@MainActor
final class RMuxLifecycle: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let stores = ForwardingStore.live.allObjects.filter(\.hasTasks)
        guard !stores.isEmpty else { return .terminateNow }
        stores.forEach { $0.stopAll() }
        Task {
            while stores.contains(where: \.hasTasks) { try? await Task.sleep(for: .milliseconds(100)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
