import SwiftUI

@main
@MainActor
enum RMuxMain {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--renderer-check" {
            guard let command = Remote.terminalCommand(host: "localhost", arguments: ["--version"]),
                  TerminalSurface.checkRenderer(command: command) else {
                FileHandle.standardError.write(Data("The embedded terminal did not display the bundled CLI output.\n".utf8))
                exit(1)
            }
            return
        }
        RMuxApp.main()
    }
}

struct RMuxApp: App {
    var body: some Scene {
        WindowGroup("RMux") {
            WorkspaceView()
                .frame(minWidth: 780, minHeight: 460)
        }
        .defaultSize(width: 1140, height: 710)
    }
}

private struct TerminalTab: Identifiable {
    let id = UUID()
    let title: String
    let command: String
}

private struct Preview {
    let pane: Pane
    var output: String?
    var error: String?
}

@MainActor
private final class Workspace: ObservableObject {
    @Published private(set) var host: String?
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var browsing = false
    @Published private(set) var error: String?
    @Published private(set) var preview: Preview?
    @Published private(set) var tabs: [TerminalTab] = []
    @Published var activeTab: UUID?

    private var browseTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?

    func browse(host: String) {
        browseTask?.cancel()
        closePreview()
        if self.host != host { sessions = [] }
        self.host = host
        error = nil
        browsing = true
        browseTask = Task { [weak self] in
            do {
                let result = try await Remote.tree(host: host)
                guard !Task.isCancelled else { return }
                self?.sessions = result
            } catch {
                guard !Task.isCancelled else { return }
                self?.sessions = []
                self?.error = error.localizedDescription
            }
            self?.browsing = false
        }
    }

    func showPreview(_ pane: Pane) {
        guard let host else { return }
        previewTask?.cancel()
        preview = Preview(pane: pane)
        previewTask = Task { [weak self] in
            do {
                let output = try await Remote.preview(host: host, pane: pane.id)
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
        guard let host else { return }
        openTerminal(host: host, title: "\(session.name) @ \(host)", arguments: ["attach", session.id])
    }

    func openTerminal(host: String, title: String, arguments: [String]) {
        guard let command = Remote.terminalCommand(host: host, arguments: arguments) else {
            error = "The bundled rmux executable is missing."
            return
        }
        let tab = TerminalTab(title: title, command: command)
        tabs.append(tab)
        activeTab = tab.id
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if activeTab == id {
            activeTab = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }

    func cancelQueries() {
        browseTask?.cancel()
        previewTask?.cancel()
    }
}

@MainActor
private struct WorkspaceView: View {
    @AppStorage("sshHost") private var sshHost = ""
    @StateObject private var workspace = Workspace()

    private var host: String { sshHost.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 245, idealWidth: 280, maxWidth: 380)
            terminalArea.frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
            if let preview = workspace.preview {
                previewArea(preview).frame(minWidth: 245, idealWidth: 340, maxWidth: 480)
            }
        }
        .onDisappear(perform: workspace.cancelQueries)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("SSH host or alias", text: $sshHost)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(browse)
                HStack {
                    Button("Find Sessions", action: browse)
                        .buttonStyle(.borderedProminent)
                    Spacer(minLength: 0)
                    Button("SSH") { workspace.openTerminal(host: host, title: host, arguments: ["shell"]) }
                    Button("SFTP") { workspace.openTerminal(host: host, title: "SFTP @ \(host)", arguments: ["sftp"]) }
                }
                .disabled(host.isEmpty)
            }
            .padding(12)
            Divider()

            if workspace.browsing {
                ProgressView().controlSize(.small).padding(12)
            }
            if let error = workspace.error {
                ScrollView {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            } else if workspace.sessions.isEmpty, workspace.host != nil, !workspace.browsing {
                Text("No tmux sessions found.").foregroundStyle(.secondary).padding(12)
            } else {
                List(workspace.sessions) { session in
                    sessionRow(session)
                }
                .listStyle(.sidebar)
            }
            Spacer(minLength: 0)
        }
        .background(.regularMaterial)
    }

    private func browse() {
        if !host.isEmpty { workspace.browse(host: host) }
    }

    private func sessionRow(_ session: Session) -> some View {
        DisclosureGroup {
            ForEach(session.windows) { window in
                DisclosureGroup {
                    ForEach(window.panes) { pane in
                        Button { workspace.showPreview(pane) } label: {
                            Label(pane.label, systemImage: "terminal")
                        }
                        .buttonStyle(.plain)
                        .help(pane.cwd)
                    }
                } label: {
                    Text("\(window.index)  \(window.name)").lineLimit(1)
                }
            }
        } label: {
            HStack {
                Text(session.name).lineLimit(1)
                Spacer(minLength: 4)
                Button { workspace.attach(session) } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Attach to \(session.name)")
                .help("Attach to \(session.name)")
            }
        }
    }

    private var terminalArea: some View {
        VStack(spacing: 0) {
            if workspace.tabs.isEmpty {
                ContentUnavailableView("No Terminal Open", systemImage: "terminal", description: Text("Attach to a tmux session or open SSH."))
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(workspace.tabs) { tab in
                            HStack(spacing: 5) {
                                Button(tab.title) { workspace.activeTab = tab.id }
                                    .buttonStyle(.plain)
                                    .lineLimit(1)
                                Button { workspace.closeTab(tab.id) } label: {
                                    Image(systemName: "xmark").font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Close \(tab.title)")
                            }
                            .padding(6)
                            .background(workspace.activeTab == tab.id ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(6)
                }
                Divider()
                ZStack {
                    ForEach(workspace.tabs) { tab in
                        let selected = workspace.activeTab == tab.id
                        TerminalView(command: tab.command, visible: selected) { workspace.closeTab(tab.id) }
                            .opacity(selected ? 1 : 0)
                            .allowsHitTesting(selected)
                            .accessibilityHidden(!selected)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func previewArea(_ preview: Preview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(preview.pane.label).font(.headline)
                    Text(preview.pane.cwd).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button { workspace.showPreview(preview.pane) } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh preview")
                    .accessibilityLabel("Refresh preview")
                Button { workspace.closePreview() } label: { Image(systemName: "xmark") }
                    .help("Close preview")
                    .accessibilityLabel("Close preview")
            }
            .padding(12)
            Divider()
            if let content = preview.error ?? preview.output {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: content.isEmpty ? "No output" : content)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(12)
                }
            } else {
                ProgressView().controlSize(.small).padding(12)
            }
            Spacer(minLength: 0)
        }
        .background(.regularMaterial)
    }
}
