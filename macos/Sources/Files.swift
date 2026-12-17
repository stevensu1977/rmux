import AppKit
import Combine
import SwiftUI

struct FileItem: Decodable, Identifiable, Hashable {
    var id: String { name }
    let name: String
    let size: UInt64
    let modified: Double
    let permissions: UInt32
    let kind: String
    var isDirectory: Bool { kind == "directory" }
    var isFile: Bool { kind == "file" }
    var sizeLabel: String { isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file) }
    var kindLabel: String { isDirectory ? "Folder" : kind == "symlink" ? "Link" : (name as NSString).pathExtension.uppercased().isEmpty ? "File" : (name as NSString).pathExtension.uppercased() }
    var icon: String { isDirectory ? "folder.fill" : kind == "symlink" ? "link" : "doc" }
    var permissionLabel: String { String(format: "%04o", permissions & 0o7777) }
}
struct FileListing: Decodable { let path: String; let entries: [FileItem] }
struct TransferEvent: Decodable, Sendable {
    let event: String
    let bytes: UInt64?
    let total: UInt64?
    let phase: String?
    let sha256: String?
}

@MainActor
final class FilePane: ObservableObject {
    @Published private(set) var path = ""
    @Published var address = ""
    @Published private(set) var entries: [FileItem] = []
    @Published var selection: Set<String> = []
    @Published var filter = ""
    @Published var showHidden = false
    @Published var sortField = "name"
    @Published var ascending = true
    @Published private(set) var loading = false
    @Published var error: String?
    @Published private(set) var history: [String] = []
    @Published private(set) var historyIndex = -1
    let profile: HostProfile?
    private let load: ((String) async throws -> FileListing)?
    private var task: Task<Void, Never>?
    var canBack: Bool { historyIndex > 0 }
    var canForward: Bool { historyIndex + 1 < history.count }
    var selected: [FileItem] { visible.filter { selection.contains($0.id) } }
    var visible: [FileItem] {
        entries.filter { (showHidden || !$0.name.hasPrefix(".")) && (filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter)) }
            .sorted { a, b in
                if a.id == b.id { return false }
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                let result: Bool
                switch sortField {
                case "size": result = a.size == b.size ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.size < b.size
                case "modified": result = a.modified == b.modified ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.modified < b.modified
                case "kind": result = a.kindLabel == b.kindLabel ? a.name.localizedStandardCompare(b.name) == .orderedAscending : a.kindLabel < b.kindLabel
                default: result = a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return ascending ? result : !result
            }
    }
    init(profile: HostProfile? = nil, listing: FileListing? = nil,
         load: ((String) async throws -> FileListing)? = nil) {
        self.profile = profile
        self.load = load
        if let listing { path = listing.path; address = path; entries = listing.entries; history = [path]; historyIndex = 0 }
    }
    func child(_ name: String) -> String { Self.join(path, name) }
    static func join(_ parent: String, _ name: String) -> String { (parent == "/" ? "/" : parent + "/") + name }
    func refresh() { navigate(path.isEmpty ? (profile == nil ? FileManager.default.homeDirectoryForCurrentUser.path : ".") : path, record: false) }
    func up() { guard !path.isEmpty else { return }; navigate((path as NSString).deletingLastPathComponent.isEmpty ? "/" : (path as NSString).deletingLastPathComponent) }
    func back() { guard canBack else { return }; navigate(history[historyIndex - 1], historyTarget: historyIndex - 1) }
    func forward() { guard canForward else { return }; navigate(history[historyIndex + 1], historyTarget: historyIndex + 1) }
    func navigate(_ destination: String, record: Bool = true, historyTarget: Int? = nil) {
        task?.cancel(); loading = true; error = nil
        let profile = profile
        task = Task { [weak self] in
            do {
                let listing: FileListing
                if let load = self?.load {
                    listing = try await load(destination)
                } else if let profile {
                    listing = try await JSONDecoder().decode(FileListing.self, from: Remote.query(profile: profile, ["files", "list", "--", destination]))
                } else {
                    listing = try await Task.detached { try Self.localListing(destination) }.value
                }
                guard !Task.isCancelled, let self else { return }
                path = listing.path; address = path; entries = listing.entries; selection = []
                if let historyTarget { historyIndex = historyTarget }
                else if (record || history.isEmpty) && (historyIndex < 0 || history[historyIndex] != path) {
                    history = Array(history.prefix(historyIndex + 1)) + [path]; historyIndex = history.count - 1
                }
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error.localizedDescription; self?.loading = false
            }
        }
    }
    nonisolated static func localListing(_ input: String) throws -> FileListing {
        let path = (input as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        let entries = try urls.map { url -> FileItem in
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let type = attrs[.type] as? FileAttributeType
            let kind = type == .typeDirectory ? "directory" : type == .typeSymbolicLink ? "symlink" : type == .typeRegular ? "file" : "special"
            return FileItem(name: url.lastPathComponent, size: (attrs[.size] as? NSNumber)?.uint64Value ?? 0,
                            modified: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                            permissions: (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0, kind: kind)
        }
        return FileListing(path: url.path, entries: entries)
    }
    func stop() { task?.cancel() }
}

struct FileTransfer: Identifiable {
    enum State: String { case queued = "Queued", running = "Transferring", complete = "Complete", failed = "Failed", cancelled = "Cancelled" }
    let id = UUID()
    let createdAt = Date()
    let upload: Bool
    let local: String
    let remote: String
    let overwrite: Bool
    var state = State.queued
    var bytes: UInt64 = 0
    var total: UInt64 = 0
    var phase = "transferring"
    var sha256: String?
    var error: String?
    var startedAt: Date?
    var name: String { (local as NSString).lastPathComponent }
    var fraction: Double { total == 0 ? (state == .complete ? 1 : 0) : min(1, Double(bytes) / Double(total)) }
    var speed: String {
        guard let startedAt, bytes > 0 else { return "Preparing…" }
        let rate = Double(bytes) / max(0.1, Date().timeIntervalSince(startedAt))
        return ByteCountFormatter.string(fromByteCount: Int64(min(rate, Double(Int64.max))), countStyle: .file) + "/s"
    }
}

@MainActor
final class FileWorkspace: ObservableObject {
    typealias Transfer = (HostProfile, [String], @escaping @Sendable (TransferEvent) -> Void) async throws -> TransferEvent
    let profile: HostProfile
    let local: FilePane
    let remote: FilePane
    @Published private(set) var transfers: [FileTransfer] = []
    @Published var error: String?
    private var worker: Task<Void, Never>?
    private var activeID: UUID?
    private var generation = UUID()
    private let transfer: Transfer
    init(profile: HostProfile, local: FilePane? = nil, remote: FilePane? = nil,
         transfer: @escaping Transfer = { try await Remote.transfer(profile: $0, arguments: $1, progress: $2) }) {
        self.profile = profile; self.local = local ?? FilePane(); self.remote = remote ?? FilePane(profile: profile)
        self.transfer = transfer
    }
    var pendingCount: Int { transfers.filter { $0.state == .queued || $0.state == .running }.count }
    func start() { if local.path.isEmpty { local.refresh() }; if remote.path.isEmpty { remote.refresh() } }
    func enqueue(upload: Bool, local: String, remote: String, overwrite: Bool = false) {
        transfers.append(FileTransfer(upload: upload, local: local, remote: remote, overwrite: overwrite))
        runNext()
    }
    private func runNext() {
        guard worker == nil, let index = transfers.firstIndex(where: { $0.state == .queued }) else { return }
        let job = transfers[index]; activeID = job.id
        transfers[index].state = .running; transfers[index].startedAt = Date()
        let generation = UUID(); self.generation = generation
        worker = Task { [weak self] in
            guard let self else { return }
            do {
                var args = job.upload ? ["upload", "--", job.local, job.remote] : ["download", "--", job.remote, job.local]
                if job.overwrite { args.insert("--overwrite", at: 1) }
                let completion = try await transfer(profile, args) { [weak self] event in
                    Task { @MainActor in self?.update(job.id, event: event, generation: generation) }
                }
                try Task.checkCancellation()
                update(job.id, event: completion, generation: generation)
                if let index = transfers.firstIndex(where: { $0.id == job.id }) {
                    guard transfers[index].sha256 != nil else { throw FileOperationError("The transfer ended without a verified completion result.") }
                    transfers[index].state = .complete; transfers[index].bytes = transfers[index].total
                }
            } catch {
                if let index = transfers.firstIndex(where: { $0.id == job.id }), transfers[index].state != .cancelled {
                    transfers[index].state = Task.isCancelled ? .cancelled : .failed
                    transfers[index].error = error.localizedDescription
                }
            }
            local.refresh(); remote.refresh()
            worker = nil; activeID = nil; runNext()
        }
    }
    private func update(_ id: UUID, event: TransferEvent, generation: UUID) {
        guard self.generation == generation, let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].state == .running else { return }
        if event.phase != nil && event.phase != transfers[index].phase { transfers[index].startedAt = Date() }
        transfers[index].bytes = event.bytes ?? transfers[index].bytes
        transfers[index].total = event.total ?? transfers[index].total
        transfers[index].phase = event.phase ?? transfers[index].phase
        if event.event == "complete" { transfers[index].sha256 = event.sha256 }
    }
    func cancel(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }),
              transfers[index].state == .queued || transfers[index].state == .running else { return }
        transfers[index].state = .cancelled
        if activeID == id { worker?.cancel() }
    }
    func cancelAll() { for transfer in transfers where transfer.state == .queued || transfer.state == .running { cancel(transfer.id) } }
    func retry(_ id: UUID) {
        guard let job = transfers.first(where: { $0.id == id }),
              job.state == .failed || job.state == .cancelled else { return }
        enqueue(upload: job.upload, local: job.local, remote: job.remote, overwrite: job.overwrite)
    }
    func clearFinished() { transfers.removeAll { $0.state != .queued && $0.state != .running } }
    func perform(_ arguments: [String], localAction: (() throws -> Void)? = nil) {
        Task {
            do {
                if let localAction { try localAction() }
                else { _ = try await Remote.query(profile: profile, ["files"] + arguments) }
                local.refresh(); remote.refresh()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// Files owns its connection choice independently of terminal and sidebar selection.
/// Each workspace keeps an immutable profile so queued jobs and retries retain their destination.
@MainActor
final class FilesStore: ObservableObject {
    struct TransferRow: Identifiable {
        var id: UUID { job.id }
        let owner: FileWorkspace
        let job: FileTransfer
    }
    let local: FilePane
    @Published private(set) var current: FileWorkspace?
    @Published var choosingHost = true
    @Published var queueExpanded = true
    @Published var error: String?
    private var browsers: [FileWorkspace] = []
    private var observations: [AnyCancellable] = []
    private let makeBrowser: (HostProfile, FilePane) -> FileWorkspace

    init(local: FilePane? = nil,
         makeBrowser: ((HostProfile, FilePane) -> FileWorkspace)? = nil) {
        self.local = local ?? FilePane()
        self.makeBrowser = makeBrowser ?? { FileWorkspace(profile: $0, local: $1) }
        observations.append(self.local.objectWillChange.sink { [weak self] in self?.objectWillChange.send() })
    }
    var transfers: [TransferRow] {
        browsers.flatMap { owner in owner.transfers.map { TransferRow(owner: owner, job: $0) } }
            .sorted { $0.job.createdAt < $1.job.createdAt }
    }
    var pendingCount: Int { browsers.reduce(0) { $0 + $1.pendingCount } }
    func start() { if local.path.isEmpty { local.refresh() }; if !choosingHost { current?.start() } }
    func select(_ profile: HostProfile) {
        if let existing = browsers.first(where: { $0.profile == profile }) { current = existing }
        else {
            let browser = makeBrowser(profile, local)
            browsers.append(browser)
            observations.append(browser.objectWillChange.sink { [weak self] in self?.objectWillChange.send() })
            observations.append(browser.remote.objectWillChange.sink { [weak self] in self?.objectWillChange.send() })
            current = browser
        }
        choosingHost = false
        current?.start()
    }
    func cancelAll() { browsers.forEach { $0.cancelAll() } }
    func clearFinished() { browsers.forEach { $0.clearFinished() } }
}

struct FileOperationError: LocalizedError { let errorDescription: String?; init(_ message: String) { errorDescription = message } }
