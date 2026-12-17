import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct FileBrowserView: View {
    @ObservedObject var store: FilesStore
    let profiles: [HostProfile]
    let onAddHost: () -> Void
    let onClose: () -> Void
    @State private var hostSearch = ""
    @State private var pending: [PendingFile] = []
    @State private var pendingOwner: FileWorkspace?
    @State private var conflicts = false
    @State private var action: FileAction?
    @State private var name = ""
    @State private var showNamePrompt = false
    @State private var deleting = false

    static func checkRenderer(output: String) -> Bool {
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let profile = HostProfile(name: "Development", destination: "devbox")
        let items = [
            FileItem(name: "media", size: 0, modified: 1_797_404_400, permissions: 0o755, kind: "directory"),
            FileItem(name: "game-demo.mp4", size: 133_780_000, modified: 1_797_404_400, permissions: 0o644, kind: "file"),
            FileItem(name: "README.md", size: 4280, modified: 1_797_404_400, permissions: 0o644, kind: "file")
        ]
        let local = FilePane(listing: FileListing(path: "/Users/developer/Downloads", entries: items),
                             load: { FileListing(path: $0, entries: items) })
        let remote = FilePane(profile: profile, listing: FileListing(path: "/home/ubuntu/project", entries: items),
                              load: { FileListing(path: $0, entries: items) })
        local.selection = ["game-demo.mp4"]
        let ssm = HostProfile(name: "Private instance", destination: "i-0123456789abcdef0",
                              connectionType: .ssm, awsRegion: "us-west-2")
        let store = FilesStore(local: local) { selected, local in
            FileWorkspace(profile: selected, local: local,
                          remote: selected.id == profile.id ? remote :
                            FilePane(profile: selected, listing: FileListing(path: "/home/ssm-user", entries: items),
                                     load: { FileListing(path: $0, entries: items) }),
                          transfer: { profile, _, _ in
                if profile.connectionType == .ssm { throw FileOperationError("Connection interrupted. Retry this transfer.") }
                return TransferEvent(event: "complete", bytes: 4280, total: 4280, phase: nil, sha256: "fixture")
            })
        }
        let host = NSHostingView(rootView: FileBrowserView(store: store, profiles: [profile, ssm], onAddHost: {}, onClose: {})
            .preferredColorScheme(.dark).tint(Workbench.accent))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        func capture(_ path: String) -> Bool {
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            host.layoutSubtreeIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
            do { try png.write(to: URL(fileURLWithPath: path)); return true } catch { return false }
        }
        guard capture(output) else { return false }
        store.select(profile)
        guard capture((output as NSString).deletingPathExtension + "-ssh.png") else { return false }
        store.select(ssm)
        guard capture((output as NSString).deletingPathExtension + "-ssm.png") else { return false }
        store.select(profile)
        store.current?.enqueue(upload: true, local: "/Users/developer/Downloads/README.md", remote: "/home/ubuntu/project/README.md")
        store.select(ssm)
        store.current?.enqueue(upload: false, local: "/Users/developer/Downloads/game-demo.mp4", remote: "/home/ssm-user/game-demo.mp4")
        guard capture((output as NSString).deletingPathExtension + "-queue.png") else { return false }
        return store.transfers.count == 2 && store.transfers.contains { $0.job.state == .failed }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.gearshape").foregroundStyle(Workbench.accent)
                Text("Files").font(.headline)
                Text("Local ↔ Remote").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if let workspace = activeWorkspace {
                    Text(workspace.profile.connectionType == .ssm ? "AWS SSM" : "SSH · SFTP")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Workbench.accent)
                    Button { chooseUpload(workspace) } label: { Label("Upload…", systemImage: "arrow.up") }
                        .disabled(workspace.remote.path.isEmpty || workspace.remote.loading || workspace.remote.error != nil)
                    Button { prepareSelection(upload: false, workspace: workspace) } label: { Label("Download", systemImage: "arrow.down") }
                        .disabled(!workspace.remote.selected.contains { $0.isFile } || workspace.local.path.isEmpty)
                }
                Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).help("Close files (⌘W)")
            }.padding(.horizontal, 16).frame(height: 48).background(Workbench.sidebar)
            Divider().overlay(Workbench.line)
            HSplitView {
                FilePaneView(pane: store.local, title: "Local", subtitle: "This Mac", remote: false,
                             transfer: { if let workspace = activeWorkspace { prepareSelection(upload: true, workspace: workspace) } }, uploadDrop: nil,
                             canTransfer: activeWorkspace.map { !$0.remote.path.isEmpty && !$0.remote.loading && $0.remote.error == nil } ?? false,
                             action: { beginAction($0, local: true) })
                    .frame(minWidth: 270, maxWidth: .infinity)
                if let workspace = activeWorkspace {
                    FilePaneView(pane: workspace.remote, title: workspace.profile.displayName,
                                 subtitle: "\(workspace.profile.connectionType == .ssm ? "AWS SSM" : "SSH · SFTP") · \(workspace.profile.connectionSummary)", remote: true,
                                 transfer: { prepareSelection(upload: false, workspace: workspace) },
                                 uploadDrop: { prepareUploads($0, workspace: workspace) },
                                 canTransfer: !store.local.path.isEmpty,
                                 changeHost: { store.choosingHost = true },
                                 action: { beginAction($0, local: false) })
                        .id(ObjectIdentifier(workspace))
                        .frame(minWidth: 270, maxWidth: .infinity)
                } else {
                    hostChooser.frame(minWidth: 270, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if !store.transfers.isEmpty { transferQueue }
        }
        .background(Workbench.background)
        .task { store.start() }
        .alert("File operation failed", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { clearError() } })) {
            Button("OK") { clearError() }
        } message: { Text(operationError ?? "") }
        .alert(action?.kind == .mkdir ? "New folder" : "Rename", isPresented: $showNamePrompt) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) { action = nil }
            Button("Save", action: commitName).disabled(!validName)
        } message: { Text("Enter a name in the current folder.") }
        .confirmationDialog("Delete selected item?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: commitDelete)
        } message: { Text("\(action?.item?.name ?? "") will be permanently removed. Only empty folders can be deleted.") }
        .confirmationDialog("Files already exist", isPresented: $conflicts, titleVisibility: .visible) {
            Button("Replace existing files") { enqueuePending(replace: true) }
            Button("Skip existing files") { enqueuePending(replace: false) }
            Button("Cancel", role: .cancel) { pending = []; pendingOwner = nil }
        } message: {
            Text(pending.filter(\.exists).map(\.name).prefix(8).joined(separator: "\n") + "\nReplacement happens only after the transfer is verified.")
        }
    }

    private var activeWorkspace: FileWorkspace? { store.choosingHost ? nil : store.current }
    private var operationError: String? { store.error ?? store.current?.error }
    private func clearError() { store.error = nil; store.current?.error = nil }

    private var hostChooser: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack").foregroundStyle(Workbench.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Select Host").font(.system(size: 13, weight: .semibold))
                    Text("Connect to browse and transfer files").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                if store.current != nil {
                    Button("Back") { store.choosingHost = false }.buttonStyle(.plain).foregroundStyle(Workbench.accent)
                }
            }.padding(.horizontal, 16).frame(height: 61)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search hosts", text: $hostSearch).textFieldStyle(.plain)
            }.font(.system(size: 12)).padding(.horizontal, 16).frame(height: 36).background(Workbench.raised.opacity(0.45))
            Divider().overlay(Workbench.line)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    Text("SAVED HOSTS").font(.system(size: 10, weight: .medium, design: .monospaced))
                        .tracking(1.4).foregroundStyle(.secondary).padding(.vertical, 10)
                    ForEach(matchingHosts) { profile in
                        Button { store.select(profile) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: profile.connectionType == .ssm ? "cloud" : "server.rack")
                                    .font(.system(size: 20)).foregroundStyle(Workbench.accent)
                                    .frame(width: 44, height: 44).background(Workbench.raised, in: RoundedRectangle(cornerRadius: 10))
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(profile.displayName).font(.system(size: 13, weight: .medium))
                                    Text(profile.connectionSummary).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                                    Text(profile.connectionType == .ssm ? "AWS SSM" : "SSH · SFTP")
                                        .font(.system(size: 10)).foregroundStyle(Workbench.accent)
                                }.lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Workbench.raised.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if matchingHosts.isEmpty {
                        Text(profiles.isEmpty ? "Add a host to browse remote files." : "No matching hosts.")
                            .font(.callout).foregroundStyle(.secondary).padding(.vertical, 16)
                    }
                    Button(action: onAddHost) { Label("Add Host…", systemImage: "plus") }
                        .buttonStyle(.plain).foregroundStyle(Workbench.accent).padding(.vertical, 12)
                }.padding(16)
            }
            Divider().overlay(Workbench.line)
            Text("Files connects independently of your terminal.")
                .font(.system(size: 10)).foregroundStyle(.secondary).padding(12)
        }.background(Workbench.background)
    }
    private var matchingHosts: [HostProfile] {
        profiles.filter { hostSearch.isEmpty || "\($0.displayName) \($0.connectionSummary) \($0.shellLabel)".localizedCaseInsensitiveContains(hostSearch) }
    }

    private var transferQueue: some View {
        VStack(spacing: 0) {
            Divider().overlay(Workbench.line)
            HStack {
                Button { store.queueExpanded.toggle() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: store.queueExpanded ? "chevron.down" : "chevron.right")
                        Text("TRANSFERS").tracking(1.4)
                        Text("\(store.pendingCount) pending").foregroundStyle(.secondary)
                    }.font(.system(size: 10, weight: .medium, design: .monospaced))
                }.buttonStyle(.plain)
                Spacer()
                if store.pendingCount > 0 { Button("Cancel all") { store.cancelAll() }.buttonStyle(.plain) }
                Button("Clear finished") { store.clearFinished() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).frame(height: 34)
            if store.queueExpanded {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.transfers) { row in transferRow(row.job, workspace: row.owner) }
                    }
                }.frame(height: min(176, CGFloat(store.transfers.count) * 62))
            }
        }.background(Workbench.sidebar)
    }
    private func transferRow(_ job: FileTransfer, workspace: FileWorkspace) -> some View {
        let route = job.upload ? "Local → \(workspace.profile.displayName)" : "\(workspace.profile.displayName) → Local"
        let detail = route + (job.error.map { " · " + $0 } ?? "")
        return HStack(spacing: 12) {
            Image(systemName: job.upload ? "arrow.up.circle" : "arrow.down.circle")
                .font(.system(size: 20)).foregroundStyle(Workbench.accent)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(job.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer()
                    Text(job.state == .running ? (job.phase == "verifying" ? "Verifying SHA-256" : job.speed) : job.state.rawValue)
                        .foregroundStyle(job.state == .failed ? Color.red : .secondary)
                }
                if job.state == .running {
                    ProgressView(value: job.fraction).progressViewStyle(.linear).controlSize(.small)
                }
                HStack {
                    Text(detail).lineLimit(1).help(detail + "\n" + job.local + "\n" + job.remote)
                    Spacer()
                    if job.state == .complete {
                        Label("SHA-256 verified", systemImage: "checkmark.shield").foregroundStyle(Workbench.accent).help(job.sha256 ?? "")
                    } else if job.total > 0 {
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(clamping: job.bytes), countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: Int64(clamping: job.total), countStyle: .file))")
                    }
                }.font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if job.state == .running || job.state == .queued {
                Button { workspace.cancel(job.id) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.plain).help("Cancel transfer")
            } else if job.state == .failed || job.state == .cancelled {
                Button { workspace.retry(job.id) } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.plain).help("Retry transfer")
            }
        }.padding(.horizontal, 16).padding(.vertical, 9)
            .overlay(alignment: .bottom) { Workbench.line.frame(height: 1) }
    }

    private func chooseUpload(_ workspace: FileWorkspace) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: workspace.local.path)
        panel.prompt = "Upload"
        guard panel.runModal() == .OK else { return }
        prepareUploads(panel.urls, workspace: workspace)
    }
    private func prepareSelection(upload: Bool, workspace: FileWorkspace) {
        if upload {
            prepareUploads(workspace.local.selected.filter(\.isFile).map { URL(fileURLWithPath: workspace.local.child($0.name)) }, workspace: workspace)
        } else {
            pendingOwner = workspace
            pending = workspace.remote.selected.filter(\.isFile).map { item in
                PendingFile(upload: false, local: workspace.local.child(item.name), remote: workspace.remote.child(item.name),
                            exists: FileManager.default.fileExists(atPath: workspace.local.child(item.name)))
            }
            confirmOrEnqueue()
        }
    }
    private func prepareUploads(_ urls: [URL], workspace: FileWorkspace) {
        guard !workspace.remote.path.isEmpty, !workspace.remote.loading, workspace.remote.error == nil else { return }
        pendingOwner = workspace
        pending = urls.compactMap { url in
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), attrs[.type] as? FileAttributeType == .typeRegular else {
                workspace.error = "Choose regular files. Folders and symbolic links can be browsed but are not transferred recursively."; return nil
            }
            return PendingFile(upload: true, local: url.path, remote: workspace.remote.child(url.lastPathComponent),
                               exists: workspace.remote.entries.contains { $0.name == url.lastPathComponent })
        }
        confirmOrEnqueue()
    }
    private func confirmOrEnqueue() {
        guard !pending.isEmpty else { return }
        if pending.contains(where: \.exists) { conflicts = true } else { enqueuePending(replace: false) }
    }
    private func enqueuePending(replace: Bool) {
        guard let workspace = pendingOwner else { return }
        for job in pending where !job.exists || replace {
            workspace.enqueue(upload: job.upload, local: job.local, remote: job.remote, overwrite: replace && job.exists)
        }
        pending = []; pendingOwner = nil
        store.queueExpanded = true
    }
    private var validName: Bool { !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0") }
    private func beginAction(_ kind: FileAction.Kind, local: Bool) {
        guard let pane = local ? store.local : activeWorkspace?.remote else { return }
        action = FileAction(kind: kind, local: local, item: pane.selected.first, parent: pane.path, owner: local ? nil : activeWorkspace)
        name = kind == .mkdir ? "Untitled folder" : pane.selected.first?.name ?? ""
        if kind == .delete { deleting = true } else { showNamePrompt = true }
    }
    private func commitName() {
        guard validName, let action else { return }
        let destination = FilePane.join(action.parent, name)
        if action.kind == .mkdir {
            perform(action, ["mkdir", "--", destination], localAction: action.local ? {
                try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: false)
            } : nil)
        } else if let item = action.item {
            let source = FilePane.join(action.parent, item.name)
            perform(action, ["rename", "--", source, destination], localAction: action.local ? {
                try FileManager.default.moveItem(atPath: source, toPath: destination)
            } : nil)
        }
        self.action = nil
    }
    private func commitDelete() {
        guard let action, let item = action.item else { return }
        let path = FilePane.join(action.parent, item.name)
        var args = ["remove"]; if item.isDirectory { args += ["--directory"] }; args += ["--", path]
        perform(action, args, localAction: action.local ? {
            if item.isDirectory {
                guard Darwin.rmdir(path) == 0 else {
                    throw FileOperationError("Cannot remove the folder. It must be empty and writable.")
                }
            } else { try FileManager.default.removeItem(atPath: path) }
        } : nil)
        self.action = nil
    }
    private func perform(_ action: FileAction, _ arguments: [String], localAction: (() throws -> Void)?) {
        if let localAction {
            do { try localAction(); store.local.refresh() }
            catch { store.error = error.localizedDescription }
        } else { action.owner?.perform(arguments) }
    }
}

private struct PendingFile { let upload: Bool; let local: String; let remote: String; let exists: Bool; var name: String { (local as NSString).lastPathComponent } }
private struct FileAction {
    enum Kind { case mkdir, rename, delete }
    let kind: Kind; let local: Bool; let item: FileItem?; let parent: String; let owner: FileWorkspace?
}

@MainActor
private struct FilePaneView: View {
    @ObservedObject var pane: FilePane
    let title: String
    let subtitle: String
    let remote: Bool
    let transfer: () -> Void
    let uploadDrop: (([URL]) -> Void)?
    var canTransfer = true
    var changeHost: (() -> Void)? = nil
    let action: (FileAction.Kind) -> Void
    @State private var sortOrder = [KeyPathComparator(\FileItem.name)]
    @State private var dropTarget = false
    @State private var editingPath = false

    var body: some View {
        VStack(spacing: 0) {
            heading
            navigation
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                TextField("Filter files", text: $pane.filter).textFieldStyle(.plain)
                if !pane.filter.isEmpty {
                    Button { pane.filter = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.font(.system(size: 11)).padding(.horizontal, 12).frame(height: 32)
            Divider().overlay(Workbench.line)
            ZStack {
                fileTable
                if pane.loading && pane.entries.isEmpty { ProgressView().controlSize(.small) }
                if let error = pane.error {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
                        Text(error).font(.callout).textSelection(.enabled).multilineTextAlignment(.center)
                        Button("Try again") { pane.refresh() }
                    }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(Workbench.background.opacity(0.97))
                } else if !pane.loading && pane.visible.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "folder").font(.system(size: 28)).foregroundStyle(.tertiary)
                        Text(pane.filter.isEmpty ? "This folder is empty" : "No matching files").foregroundStyle(.secondary)
                        if remote { Text("Drop files here to upload").font(.caption).foregroundStyle(.tertiary) }
                    }.allowsHitTesting(false)
                }
            }
            Divider().overlay(Workbench.line)
            HStack {
                Text("\(pane.visible.count) items")
                if !pane.selection.isEmpty { Text("· \(pane.selection.count) selected") }
                Spacer()
                Button { transfer() } label: { Label(remote ? "Download" : "Upload", systemImage: remote ? "arrow.down" : "arrow.up") }
                    .buttonStyle(.plain).foregroundStyle(Workbench.accent).disabled(!canTransfer || !pane.selected.contains { $0.isFile })
            }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 12).frame(height: 29)
        }
        .background(Workbench.background)
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 4).strokeBorder(Workbench.accent, lineWidth: 2).padding(3).allowsHitTesting(false) } }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTarget) { providers in
            guard let uploadDrop else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in uploadDrop([url]) } }
                }
            }
            return true
        }
    }
    private var heading: some View {
        HStack(spacing: 9) {
            Image(systemName: remote ? (pane.profile?.connectionType == .ssm ? "cloud" : "server.rack") : "laptopcomputer")
                .font(.system(size: 16)).foregroundStyle(remote ? Workbench.accent : .secondary)
                .frame(width: 32, height: 32).background(Workbench.raised, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 2) {
                if let changeHost {
                    Button(action: changeHost) {
                        HStack(spacing: 6) {
                            Text(title).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 9))
                        }
                    }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                        .help("Change host").accessibilityLabel("Change host: \(title)")
                } else { Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1) }
                Text(subtitle).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if pane.loading { ProgressView().controlSize(.mini) }
            Menu {
                Button("New folder…") { action(.mkdir) }.disabled(pane.path.isEmpty)
                Button("Rename…") { action(.rename) }.disabled(pane.selection.count != 1)
                Button("Delete…", role: .destructive) { action(.delete) }.disabled(pane.selection.count != 1)
                Divider()
                Toggle("Show hidden files", isOn: $pane.showHidden)
                Button("Copy folder path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(pane.path, forType: .string) }
                if !remote { Button("Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: pane.path) } }
                Button("Refresh") { pane.refresh() }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().help("File actions")
        }.padding(.horizontal, 12).frame(height: 61)
    }
    private var navigation: some View {
        HStack(spacing: 9) {
            Button { pane.back() } label: { Image(systemName: "chevron.left") }.disabled(!pane.canBack).help("Back")
            Button { pane.forward() } label: { Image(systemName: "chevron.right") }.disabled(!pane.canForward).help("Forward")
            Button { pane.up() } label: { Image(systemName: "arrow.up") }.disabled(pane.path.isEmpty || pane.path == "/").help("Parent folder")
            if editingPath {
                TextField("Folder path", text: $pane.address)
                    .textFieldStyle(.roundedBorder).onSubmit { pane.navigate(pane.address); editingPath = false }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Button("/") { pane.navigate("/") }
                        ForEach(Array(components.enumerated()), id: \.offset) { index, part in
                            Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.tertiary)
                            Button(part) { pane.navigate("/" + components.prefix(index + 1).joined(separator: "/")) }
                        }
                    }.lineLimit(1)
                }
            }
            Button { editingPath.toggle(); pane.address = pane.path } label: { Image(systemName: "pencil") }.help("Enter folder path")
            Button { pane.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("Refresh")
        }.buttonStyle(.plain).font(.system(size: 11)).padding(.horizontal, 12).frame(height: 36)
            .background(Workbench.raised.opacity(0.45))
    }
    private var components: [String] { pane.path.split(separator: "/").map(String.init) }
    private var fileTable: some View {
        Table(pane.visible, selection: $pane.selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name) { item in
                HStack(spacing: 8) {
                    Image(systemName: item.icon).foregroundStyle(item.isDirectory ? Workbench.accent : .secondary).frame(width: 17)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Text(item.permissionLabel).font(.system(size: 9, design: .monospaced)).foregroundStyle(.tertiary)
                    }
                }.padding(.vertical, 3).help(item.name)
                    .onDrag { remote ? NSItemProvider() : NSItemProvider(object: URL(fileURLWithPath: pane.child(item.name)) as NSURL) }
            }.width(min: 140, ideal: 210)
            TableColumn("Modified", value: \.modified) { item in
                Text(Date(timeIntervalSince1970: item.modified), format: .dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits).hour().minute())
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }.width(min: 110, ideal: 130)
            TableColumn("Size", value: \.size) { item in
                Text(item.sizeLabel).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }.width(min: 65, ideal: 75)
            TableColumn("Kind", value: \.kindLabel) { item in
                Text(item.kindLabel).font(.system(size: 10)).foregroundStyle(.secondary)
            }.width(min: 45, ideal: 50)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .font(.system(size: 12))
        .onChange(of: sortOrder) { _, order in
            guard let comparator = order.first else { return }
            pane.sortField = comparator.keyPath == \FileItem.modified ? "modified" : comparator.keyPath == \FileItem.size ? "size" : comparator.keyPath == \FileItem.kindLabel ? "kind" : "name"
            pane.ascending = comparator.order == .forward
        }
        .contextMenu(forSelectionType: String.self) { ids in
            Button(remote ? "Download" : "Upload") { pane.selection = ids; transfer() }
                .disabled(!canTransfer || !pane.entries.contains { ids.contains($0.id) && $0.isFile })
            Button("Open folder") { activate(ids) }.disabled(pane.selected.count != 1 || pane.selected.first?.isDirectory != true)
            Divider()
            Button("New folder…") { action(.mkdir) }
            Button("Rename…") { pane.selection = ids; action(.rename) }.disabled(ids.count != 1)
            Button("Delete…", role: .destructive) { pane.selection = ids; action(.delete) }.disabled(ids.count != 1)
        } primaryAction: { ids in activate(ids) }
    }
    private func activate(_ ids: Set<String>) {
        guard let name = ids.first, let item = pane.entries.first(where: { $0.id == name }) else { return }
        if item.isDirectory { pane.navigate(pane.child(item.name)) }
        else if !remote { NSWorkspace.shared.open(URL(fileURLWithPath: pane.child(item.name))) }
    }
}
