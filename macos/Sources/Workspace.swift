import AppKit
import SwiftUI

struct HostProfile: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var destination: String
    var socketKind = SocketKind.standard
    var socket = ""
    var identityFile: String?
    var connectionType = ConnectionType.ssh
    var awsRegion = ""
    var awsProfile = ""

    enum ConnectionType: String, Codable, CaseIterable {
        case ssh = "SSH"
        case ssm = "SSM"
    }

    enum SocketKind: String, Codable, CaseIterable {
        case standard = "Default"
        case name = "Socket name"
        case path = "Socket path"
    }

    var isValid: Bool {
        let target = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTarget = connectionType == .ssh ? !target.isEmpty : Self.isSSMTarget(target)
        return validTarget
            && (socketKind == .standard || !socket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var displayName: String { name.isEmpty ? destination : name }
    var shellLabel: String { connectionType == .ssm ? "SSM" : "SSH" }
    var connectionSummary: String {
        connectionType == .ssm && !awsRegion.isEmpty ? "\(destination) · \(awsRegion)" : destination
    }

    private static func isSSMTarget(_ target: String) -> Bool {
        let parts = target.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let id = parts[1]
        let validLength = parts[0] == "i" ? (id.count == 8 || id.count == 17)
            : parts[0] == "mi" && id.count == 17
        return validLength && id.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    var arguments: [String] {
        var result = connectionType == .ssm ? ["--ssm-target", destination] : ["--host", destination]
        if connectionType == .ssm {
            if !awsRegion.isEmpty { result += ["--region", awsRegion] }
            if !awsProfile.isEmpty { result += ["--profile", awsProfile] }
        }
        switch socketKind {
        case .standard: break
        case .name: result += ["--socket-name", socket]
        case .path: result += ["--socket-path", socket]
        }
        if connectionType == .ssh, let identityFile, !identityFile.isEmpty {
            result += ["--identity-file", identityFile]
        }
        return result
    }
}

extension HostProfile {
    enum CodingKeys: String, CodingKey {
        case id, name, destination, socketKind, socket, identityFile, connectionType, awsRegion, awsProfile
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        destination = try values.decode(String.self, forKey: .destination)
        socketKind = try values.decodeIfPresent(SocketKind.self, forKey: .socketKind) ?? .standard
        socket = try values.decodeIfPresent(String.self, forKey: .socket) ?? ""
        identityFile = try values.decodeIfPresent(String.self, forKey: .identityFile)
        connectionType = try values.decodeIfPresent(ConnectionType.self, forKey: .connectionType) ?? .ssh
        awsRegion = try values.decodeIfPresent(String.self, forKey: .awsRegion) ?? ""
        awsProfile = try values.decodeIfPresent(String.self, forKey: .awsProfile) ?? ""
    }
}

struct TerminalPane: Identifiable {
    let id = UUID()
    let title: String
    let command: String
    var processExited = false
}

enum TerminalTabKind: Equatable {
    case terminal, tmux

    var label: String { self == .tmux ? "tmux" : "Terminal" }
    var systemImage: String { self == .tmux ? "rectangle.stack" : "terminal" }
}

struct TerminalTab: Identifiable {
    let id = UUID()
    let profile: HostProfile
    let title: String
    let kind: TerminalTabKind
    var panes: [TerminalPane]
    var activePane: UUID
    var sideBySide = true

    init(profile: HostProfile, title: String, command: String, kind: TerminalTabKind = .terminal) {
        let pane = TerminalPane(title: title, command: command)
        self.profile = profile
        self.title = title
        self.kind = kind
        panes = [pane]
        activePane = pane.id
    }

    init(duplicating source: TerminalTab) {
        profile = source.profile
        title = source.title
        kind = source.kind
        panes = source.panes
        activePane = source.activePane
        sideBySide = source.sideBySide
        restartPanes()
    }

    mutating func restartPanes() {
        let activeIndex = panes.firstIndex { $0.id == activePane } ?? 0
        panes = panes.map { TerminalPane(title: $0.title, command: $0.command) }
        activePane = panes[activeIndex].id
    }
}

struct PanePreview {
    let profile: HostProfile
    let session: Session
    let pane: Pane
    var output: String?
    var error: String?
}

enum HostConnectionState {
    case disconnected, connecting, connected, failed

    var label: String {
        switch self {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed: return "Connection failed"
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published private(set) var profiles: [HostProfile] = []
    @Published private(set) var selectedHostID: UUID?
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var browsing = false
    @Published private(set) var hasBrowsed = false
    @Published private(set) var refreshedAt: Date?
    @Published private(set) var error: String?
    @Published private(set) var preview: PanePreview?
    @Published private(set) var tabs: [TerminalTab] = []
    @Published var activeTab: UUID?
    @Published var search = ""
    @Published private(set) var showingFiles = false
    @Published private(set) var expandedHostID: UUID?
    @Published private(set) var collapsedSessionHostIDs: Set<UUID> = []
    @Published private(set) var showingForwardings = false
    @Published private(set) var showingHost = false
    @Published private(set) var connectedProfiles: [UUID: HostProfile] = [:]
    @Published private(set) var connectingHosts: Set<UUID> = []
    @Published private(set) var connectionErrors: [UUID: String] = [:]
    let forwardings: ForwardingStore
    let fileBrowser: FilesStore
    var files: FileWorkspace? { showingFiles ? fileBrowser.current : nil }
    private var connectivityTasks: [UUID: Task<Void, Never>] = [:]
    private var monitoredProfiles: [UUID: HostProfile] = [:]
    private var connectionGenerations: [UUID: UUID] = [:]
    private let checkConnection: (HostProfile) async throws -> Void
    private let loadSessions: (HostProfile) async throws -> [Session]
    private let connectionCheckInterval: Duration
    private struct SessionSnapshot {
        let profile: HostProfile
        let sessions: [Session]
        let hasBrowsed: Bool
        let refreshedAt: Date?
        let error: String?
        let search: String
    }
    private var sessionSnapshots: [UUID: SessionSnapshot] = [:]

    var canFindSessions: Bool {
        guard let profile = selectedProfile else { return false }
        return connectedProfiles[profile.id] == profile
    }

    func connectionState(for profile: HostProfile) -> HostConnectionState {
        if connectedProfiles[profile.id] == profile { return .connected }
        if connectingHosts.contains(profile.id) { return .connecting }
        if connectionErrors[profile.id] != nil { return .failed }
        return .disconnected
    }

    func openHost(_ id: UUID) {
        let newlyOpened = selectedHostID != id || !showingHost
        selectHost(id)
        showingForwardings = false
        showingFiles = false
        closePreview()
        showingHost = true
        if newlyOpened { expandedHostID = id }
    }

    func toggleHostExpansion(_ id: UUID) {
        if expandedHostID == id { expandedHostID = nil }
        else { openHost(id); expandedHostID = id }
    }

    var sessionsExpanded: Bool {
        guard let selectedHostID else { return false }
        return !collapsedSessionHostIDs.contains(selectedHostID)
    }

    func toggleSessionsExpansion() {
        guard let selectedHostID else { return }
        if !collapsedSessionHostIDs.insert(selectedHostID).inserted {
            collapsedSessionHostIDs.remove(selectedHostID)
        }
    }

    func connectHost() {
        guard let profile = selectedProfile else { return }
        monitorConnection(profile, restart: true)
    }

    func disconnectHost(_ id: UUID) {
        connectivityTasks.removeValue(forKey: id)?.cancel()
        connectionGenerations[id] = nil
        monitoredProfiles[id] = nil
        connectedProfiles[id] = nil
        connectingHosts.remove(id)
        connectionErrors[id] = nil
        sessionSnapshots[id] = nil
        if selectedHostID == id { clearSessions() }
    }

    func openForwardings() {
        closePreview()
        showingFiles = false
        showingHost = false
        showingForwardings = true
    }
    func closeForwardings() { showingForwardings = false }

    func openFiles(profile: HostProfile? = nil) {
        showingHost = false
        showingForwardings = false
        closePreview()
        showingFiles = true
        if let profile { fileBrowser.select(profile) }
    }

    func closeFiles() { showingFiles = false }

    private let defaults: UserDefaults
    private let terminalCommand: (HostProfile, [String]) -> String?
    private var browseTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?

    var selectedProfile: HostProfile? { profiles.first { $0.id == selectedHostID } }
    var selectedTab: TerminalTab? { tabs.first { $0.id == activeTab } }
    var filteredSessions: [Session] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sessions }
        return sessions.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.windows.contains { window in
                    window.name.localizedCaseInsensitiveContains(query)
                        || window.panes.contains {
                            $0.command.localizedCaseInsensitiveContains(query)
                                || $0.cwd.localizedCaseInsensitiveContains(query)
                                || $0.id.localizedCaseInsensitiveContains(query)
                        }
                }
        }
    }

    init(defaults: UserDefaults = .standard,
         terminalCommand: @escaping (HostProfile, [String]) -> String? = {
             Remote.terminalCommand(profile: $0, arguments: $1)
         },
         checkConnection: @escaping (HostProfile) async throws -> Void = {
             _ = try await Remote.query(profile: $0, ["check"])
         },
         loadSessions: @escaping (HostProfile) async throws -> [Session] = { try await Remote.tree(profile: $0) },
         connectionCheckInterval: Duration = .seconds(15),
         fileBrowser: FilesStore? = nil) {
        self.defaults = defaults
        self.terminalCommand = terminalCommand
        self.checkConnection = checkConnection
        self.loadSessions = loadSessions
        self.connectionCheckInterval = connectionCheckInterval
        self.forwardings = defaults === UserDefaults.standard ? .shared : ForwardingStore(defaults: defaults)
        self.fileBrowser = fileBrowser ?? FilesStore()
        if let data = defaults.data(forKey: "hostProfiles"),
           let saved = try? JSONDecoder().decode([HostProfile].self, from: data) {
            profiles = saved
        } else if let legacy = defaults.string(forKey: "sshHost")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !legacy.isEmpty {
            profiles = [HostProfile(name: legacy, destination: legacy)]
        }
        let savedID = defaults.string(forKey: "selectedHostID").flatMap(UUID.init(uuidString:))
        selectedHostID = profiles.first { $0.id == savedID }?.id ?? profiles.first?.id
    }

    deinit {
        browseTask?.cancel()
        previewTask?.cancel()
        connectivityTasks.values.forEach { $0.cancel() }
    }

    func saveProfile(_ input: HostProfile) {
        var profile = input
        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.destination = profile.destination.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.socket = profile.socket.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.awsRegion = profile.awsRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.awsProfile = profile.awsProfile.trimmingCharacters(in: .whitespacesAndNewlines)
        if let path = profile.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) {
            profile.identityFile = path.isEmpty ? nil : (path as NSString).expandingTildeInPath
        }
        guard profile.isValid else { return }
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            if profiles[index] != profile { disconnectHost(profile.id) }
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        persistProfiles()
        selectHost(profile.id, force: true)
    }

    func removeProfile(_ id: UUID) {
        disconnectHost(id)
        if expandedHostID == id { expandedHostID = nil }
        collapsedSessionHostIDs.remove(id)
        profiles.removeAll { $0.id == id }
        persistProfiles()
        if selectedHostID == id { selectHost(profiles.first?.id) }
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) { defaults.set(data, forKey: "hostProfiles") }
    }

    func selectHost(_ id: UUID?, force: Bool = false) {
        guard force || id != selectedHostID else { return }
        if let profile = selectedProfile {
            sessionSnapshots[profile.id] = SessionSnapshot(
                profile: profile, sessions: sessions, hasBrowsed: hasBrowsed,
                refreshedAt: refreshedAt, error: error, search: search)
        }
        cancelQueries()
        selectedHostID = id
        if expandedHostID != id { expandedHostID = nil }
        defaults.set(id?.uuidString, forKey: "selectedHostID")
        preview = nil
        clearSessions()
        if let profile = selectedProfile, let saved = sessionSnapshots[profile.id], saved.profile == profile {
            sessions = saved.sessions
            hasBrowsed = saved.hasBrowsed
            refreshedAt = saved.refreshedAt
            error = saved.error
            search = saved.search
        }
    }

    private func clearSessions() {
        browseTask?.cancel()
        browsing = false
        sessions = []
        error = nil
        hasBrowsed = false
        refreshedAt = nil
        search = ""
    }

    func browse() {
        guard canFindSessions, let profile = selectedProfile else { return }
        browseTask?.cancel()
        error = nil
        browsing = true
        let load = loadSessions
        browseTask = Task { [weak self] in
            do {
                let result = try await load(profile)
                guard !Task.isCancelled, self?.selectedProfile == profile else { return }
                self?.sessions = result
                self?.refreshedAt = Date()
            } catch {
                guard !Task.isCancelled, self?.selectedProfile == profile else { return }
                self?.error = error.localizedDescription
            }
            self?.hasBrowsed = true
            self?.browsing = false
        }
    }

    func showPreview(_ pane: Pane, session: Session) {
        guard let profile = selectedProfile else { return }
        loadPreview(pane, session: session, profile: profile)
    }

    func refreshPreview() {
        guard let preview else { return }
        loadPreview(preview.pane, session: preview.session, profile: preview.profile)
    }

    private func loadPreview(_ pane: Pane, session: Session, profile: HostProfile) {
        showingHost = false
        showingForwardings = false
        showingFiles = false
        previewTask?.cancel()
        preview = PanePreview(profile: profile, session: session, pane: pane)
        previewTask = Task { [weak self] in
            do {
                let output = try await Remote.preview(profile: profile, pane: pane.id)
                guard !Task.isCancelled else { return }
                self?.preview?.output = output
            } catch {
                guard !Task.isCancelled else { return }
                self?.preview?.error = error.localizedDescription
            }
        }
    }

    func closePreview() {
        previewTask?.cancel()
        preview = nil
    }

    func attach(_ session: Session) {
        openTerminal(title: session.name, arguments: ["attach", session.id])
    }

    func openTerminal(title: String? = nil, arguments: [String] = ["shell"]) {
        if arguments.first == "sftp" { openFiles(profile: selectedProfile); return }
        guard let profile = selectedProfile else { return }
        let title = title ?? profile.displayName
        guard let command = terminalCommand(profile, arguments) else {
            error = "The bundled rmux executable is missing. Rebuild RMux.app."
            return
        }
        let tab = TerminalTab(profile: profile, title: title, command: command,
                              kind: arguments.first == "attach" ? .tmux : .terminal)
        showingHost = false
        showingForwardings = false
        showingFiles = false
        closePreview()
        tabs.append(tab)
        activeTab = tab.id
        monitorConnection(profile)
    }

    func splitTerminal(sideBySide: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == activeTab }), tabs[index].panes.count < 4 else { return }
        let profile = tabs[index].profile
        guard let command = terminalCommand(profile, ["shell"]) else { return }
        let pane = TerminalPane(title: "\(profile.shellLabel) · \(profile.displayName)", command: command)
        if profiles.contains(profile) { selectHost(profile.id) }
        showingHost = false
        showingForwardings = false
        showingFiles = false
        closePreview()
        tabs[index].sideBySide = sideBySide
        tabs[index].panes.append(pane)
        tabs[index].activePane = pane.id
        monitorConnection(profile)
    }

    func focusPane(tab: UUID, pane: UUID) {
        guard !showingHost, !showingForwardings, preview == nil, !showingFiles, activeTab == tab, let index = tabs.firstIndex(where: { $0.id == tab }),
              tabs[index].panes.contains(where: { $0.id == pane }), tabs[index].activePane != pane else { return }
        tabs[index].activePane = pane
    }

    func closePane(tab: UUID, pane: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tab }),
              let paneIndex = tabs[index].panes.firstIndex(where: { $0.id == pane }) else { return }
        if tabs[index].panes.count == 1 { closeTab(tab); return }
        tabs[index].panes.remove(at: paneIndex)
        if tabs[index].activePane == pane {
            tabs[index].activePane = tabs[index].panes[min(paneIndex, tabs[index].panes.count - 1)].id
        }
    }

    func terminalExited(tab: UUID, pane: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tab }),
              let paneIndex = tabs[index].panes.firstIndex(where: { $0.id == pane }) else { return }
        tabs[index].panes[paneIndex].processExited = true
    }

    func closeActivePane() {
        if showingHost {
            if let tab = selectedTab { selectTab(tab.id) }
        } else if showingForwardings {
            closeForwardings()
        } else if showingFiles {
            closeFiles()
        } else if preview != nil {
            closePreview()
        } else if let tab = selectedTab {
            closePane(tab: tab.id, pane: tab.activePane)
        }
    }

    func selectTab(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if profiles.contains(tab.profile) { selectHost(tab.profile.id) }
        closePreview()
        showingHost = false
        showingForwardings = false
        showingFiles = false
        activeTab = id
    }

    func duplicateTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let duplicate = TerminalTab(duplicating: tabs[index])
        tabs.insert(duplicate, at: index + 1)
        selectTab(duplicate.id)
        monitorConnection(duplicate.profile)
    }

    func reconnectTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        // Fresh pane identities close the old terminal surfaces and their
        // stalled processes before TerminalGroup starts the saved commands.
        tabs[index].restartPanes()
        selectTab(id)
        monitorConnection(tabs[index].profile, restart: true)
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if activeTab == id {
            activeTab = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
            if !showingHost, !showingForwardings, !showingFiles, preview == nil, let activeTab {
                selectTab(activeTab)
            }
        }
    }

    func cycleTab(_ offset: Int) {
        guard !tabs.isEmpty, let index = tabs.firstIndex(where: { $0.id == activeTab }) else { return }
        selectTab(tabs[(index + offset + tabs.count) % tabs.count].id)
    }

    func cancelQueries() {
        browseTask?.cancel()
        previewTask?.cancel()
        browsing = false
    }

    private func monitorConnection(_ profile: HostProfile, restart: Bool = false) {
        // A running tab may retain an earlier version of an edited or deleted host.
        guard profiles.contains(profile),
              restart || monitoredProfiles[profile.id] != profile else { return }
        connectivityTasks[profile.id]?.cancel()
        if connectedProfiles[profile.id] != profile { connectingHosts.insert(profile.id) }
        connectionErrors[profile.id] = nil
        monitoredProfiles[profile.id] = profile
        let generation = UUID()
        connectionGenerations[profile.id] = generation
        let check = checkConnection
        let interval = connectionCheckInterval
        connectivityTasks[profile.id] = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await check(profile)
                    try Task.checkCancellation()
                    guard self?.connectionGenerations[profile.id] == generation else { return }
                    self?.connectedProfiles[profile.id] = profile
                    self?.connectionErrors[profile.id] = nil
                } catch {
                    guard !Task.isCancelled, self?.connectionGenerations[profile.id] == generation else { return }
                    self?.connectedProfiles[profile.id] = nil
                    self?.connectionErrors[profile.id] = error.localizedDescription
                    self?.sessionSnapshots[profile.id] = nil
                    if self?.selectedHostID == profile.id { self?.clearSessions() }
                }
                self?.connectingHosts.remove(profile.id)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }
}
