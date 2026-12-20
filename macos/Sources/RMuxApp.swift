import AppKit
import SwiftUI

@main
@MainActor
enum RMuxMain {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--link-open-check" {
            guard TerminalSurface.checkLinkOpen() else { exit(1) }
            print("Native terminal link checks passed: Command-click, Markdown, wrapped URLs, OSC 8, modifier hover, and application mouse capture.")
            return
        }
        if CommandLine.arguments.dropFirst().first == "--selection-copy-check" {
            guard TerminalSurface.checkSelectionCopy() else { exit(1) }
            print("Native Ghostty clipboard checks passed: Unicode, word and line selection, drag release, Shift selection, mouse reporting, explicit copy, and OSC 52 terminal writes.")
            return
        }
        if CommandLine.arguments.dropFirst().first == "--tmux-copy-check" {
            guard let executable = CommandLine.arguments.dropFirst(2).first,
                  TerminalSurface.checkTmuxCopy(executable: executable) else { exit(1) }
            print("Tmux clipboard check passed: copy-mode selection reaches the host clipboard through OSC 52.")
            return
        }
        if CommandLine.arguments.dropFirst().first == "--files-check" {
            let output = CommandLine.arguments.dropFirst(2).first ?? "/tmp/rmux-files-check.png"
            exit(FileBrowserView.checkRenderer(output: output) ? 0 : 1)
        }
        if CommandLine.arguments.dropFirst().first == "--renderer-check" {
            guard let command = Remote.terminalCommand(host: "localhost", arguments: ["--version"]),
                  TerminalSurface.checkRenderer(command: command),
                  TerminalGroup.checkRenderer(command: command) else {
                FileHandle.standardError.write(Data("The embedded terminal did not display the bundled CLI output.\n".utf8))
                exit(1)
            }
            return
        }
        RMuxApp.main()
    }
}

struct RMuxApp: App {
    @NSApplicationDelegateAdaptor(RMuxLifecycle.self) private var lifecycle
    var body: some Scene {
        WindowGroup("RMux") {
            WorkspaceView()
                .frame(minWidth: 940, minHeight: 580)
                .preferredColorScheme(.dark)
                .tint(Workbench.accent)
        }
        .defaultSize(width: 1280, height: 800)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact)
        .commands { WorkspaceCommands() }
    }
}

private struct WorkspaceCommands: Commands {
    @FocusedObject private var workspace: Workspace?

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Terminal Tab") { workspace?.openTerminal() }
                .keyboardShortcut("t")
                .disabled(workspace?.selectedProfile == nil)
            Button("Close Pane") { workspace?.closeActivePane() }
                .keyboardShortcut("w")
                .disabled(workspace?.selectedTab == nil && workspace?.preview == nil && workspace?.showingFiles != true && workspace?.showingForwardings != true)
            Button("Open Files") { workspace?.openFiles() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
        }
        CommandMenu("Terminal") {
            Button("Split Right") { workspace?.splitTerminal(sideBySide: true) }
                .keyboardShortcut("d")
                .disabled(!canSplit)
            Button("Split Down") { workspace?.splitTerminal(sideBySide: false) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!canSplit)
            Divider()
            Button("Next Tab") { workspace?.cycleTab(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(workspace?.tabs.isEmpty != false)
            Button("Previous Tab") { workspace?.cycleTab(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(workspace?.tabs.isEmpty != false)
            Divider()
            Button("Find Sessions") { workspace?.browse() }
                .keyboardShortcut("r")
                .disabled(workspace?.canFindSessions != true)
            Button("Port Forwarding") { workspace?.openForwardings() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
        }
    }

    private var canSplit: Bool { (workspace?.selectedTab?.panes.count ?? 4) < 4 }
}

enum Workbench {
    static let background = Color(red: 16 / 255, green: 19 / 255, blue: 24 / 255)
    static let sidebar = Color(red: 23 / 255, green: 27 / 255, blue: 33 / 255)
    static let raised = Color(red: 30 / 255, green: 35 / 255, blue: 42 / 255)
    static let accent = Color(red: 133 / 255, green: 218 / 255, blue: 184 / 255)
    static let line = Color.white.opacity(0.08)
}

private extension ToolbarContent {
    @ToolbarContentBuilder
    func withoutToolbarGlass() -> some ToolbarContent {
        if #available(macOS 26.0, *) { sharedBackgroundVisibility(.hidden) }
        else { self }
    }
}

@MainActor
private struct WorkspaceView: View {
    @StateObject private var workspace: Workspace
    @State private var editingProfile: HostProfile?
    @State private var windowWidth: CGFloat = 1280
    @State private var sidebarWidth: CGFloat = 280
    @State private var titlebarLeading: CGFloat = 80
    @State private var tabBarFrame: CGRect = .zero

    private var tabBarWidth: CGFloat {
        min(620, max(180, windowWidth - sidebarWidth - 280),
            CGFloat(workspace.tabs.count) * 195 + 30)
    }

    init() {
        _workspace = StateObject(wrappedValue: CommandLine.arguments.contains("--ui-check")
                                 ? Self.visualFixture() : Workspace())
    }

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 250, idealWidth: 280, maxWidth: 360)
                .background {
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { sidebarWidth = geometry.size.width }
                            .onChange(of: geometry.size.width) { _, width in sidebarWidth = width }
                    }
                }
            terminalArea.frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Workbench.background)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { windowWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { _, width in windowWidth = width }
            }
        }
        .toolbar { toolbar }
        .focusedSceneObject(workspace)
        .sheet(item: $editingProfile) { profile in
            HostEditor(profile: profile) {
                let fromFiles = workspace.showingFiles
                workspace.saveProfile($0)
                if fromFiles { workspace.openFiles(profile: $0) }
                else { workspace.openHost($0.id) }
            }
        }
        .onDisappear(perform: workspace.cancelQueries)
        .task {
            if let flag = CommandLine.arguments.firstIndex(of: "--ui-check"),
               CommandLine.arguments.indices.contains(flag + 1) {
                await checkWindow(output: CommandLine.arguments[flag + 1])
            }
        }
    }

    private static func visualFixture() -> Workspace {
        let suite = "rmux-visual-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let files = FilesStore(local: FilePane(listing: FileListing(path: "/Users/developer/Downloads", entries: []))) { profile, local in
            FileWorkspace(profile: profile, local: local,
                          remote: FilePane(profile: profile, listing: FileListing(
                            path: profile.connectionType == .ssm ? "/home/ssm-user" : "/home/ubuntu", entries: [])))
        }
        let workspace = Workspace(defaults: defaults, terminalCommand: { _, _ in
            "/bin/sh -c 'printf \"RMux terminal layout check\\n\"; exec /bin/sleep 60'"
        }, checkConnection: { _ in },
                                  loadSessions: { profile in
            let home = "/home/\(profile.connectionType == .ssm ? "ssm-user" : "ubuntu")"
            return [
                Session(id: "$0", name: "Studio", attachedClients: 1, windows: [
                    Window(id: "@0", index: 0, name: "codex", active: true, panes: [
                        Pane(id: "%0", index: 0, active: true, command: "codex", cwd: "\(home)/studio", pid: 42)
                    ])
                ]),
                Session(id: "$1", name: "Game workspace", attachedClients: 0, windows: [
                    Window(id: "@1", index: 0, name: "node", active: true, panes: [
                        Pane(id: "%1", index: 0, active: true, command: "node", cwd: "\(home)/game", pid: 43)
                    ])
                ]),
                Session(id: "$2", name: "API development", attachedClients: 1, windows: [
                    Window(id: "@2", index: 0, name: "claude", active: true, panes: [
                        Pane(id: "%2", index: 0, active: true, command: "node", cwd: "\(home)/api", pid: 44),
                        Pane(id: "%3", index: 1, active: false, command: "zsh", cwd: "\(home)/api", pid: 45)
                    ]),
                    Window(id: "@3", index: 1, name: "tests", active: false, panes: [
                        Pane(id: "%4", index: 0, active: true, command: "python3", cwd: "\(home)/api/tests", pid: 46)
                    ])
                ]),
                Session(id: "$3", name: "Tools", attachedClients: 0, windows: [
                    Window(id: "@4", index: 0, name: "shell", active: true, panes: [
                        Pane(id: "%5", index: 0, active: true, command: "zsh", cwd: home, pid: 47)
                    ])
                ])
            ]
        }, fileBrowser: files)
        let ssh = HostProfile(name: "Development", destination: "ubuntu@devbox")
        let ssm = HostProfile(name: "Private instance", destination: "i-0123456789abcdef0",
                              connectionType: .ssm, awsRegion: "us-west-2")
        workspace.saveProfile(ssh); workspace.saveProfile(ssm)
        workspace.forwardings.save(ForwardRule(name: "Web preview", hostID: ssh.id, localPort: 8080, remotePort: 3000))
        workspace.forwardings.save(ForwardRule(name: "Private dashboard", hostID: ssm.id, localPort: 8765, remotePort: 8765))
        workspace.openHost(ssm.id)
        defaults.removePersistentDomain(forName: suite)
        return workspace
    }

    private func checkWindow(output: String) async {
        try? await Task.sleep(for: .seconds(1))
        guard let window = NSApplication.shared.windows.first(where: { $0.isVisible }) else { exit(1) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        func capture(_ path: String) -> Bool {
            guard let frame = window.contentView?.superview else { return false }
            frame.layoutSubtreeIfNeeded()
            frame.needsDisplay = true
            frame.displayIfNeeded()
            guard let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return false }
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
            do { try data.write(to: URL(fileURLWithPath: path)) } catch { return false }
            // Catch an empty main pane, including scroll views extending under the titlebar.
            var rendered = 0
            for x in [0.55, 0.70, 0.85] {
                for y in [0.35, 0.55, 0.75] {
                    if let color = bitmap.colorAt(x: Int(Double(bitmap.pixelsWide) * x),
                                                  y: Int(Double(bitmap.pixelsHigh) * y))?.usingColorSpace(.deviceRGB),
                       color.alphaComponent > 0.5,
                       color.redComponent + color.greenComponent + color.blueComponent > 0.03 {
                        rendered += 1
                    }
                }
            }
            return rendered >= 6
        }
        func tabsAlignWithWorkspace() -> Bool {
            let aligned = abs(tabBarFrame.minX - sidebarWidth - 12) <= 2
                && tabBarFrame.width >= 180 && tabBarFrame.maxX <= windowWidth - 150
            if !aligned {
                FileHandle.standardError.write(Data(
                    "Titlebar alignment failed: sidebar \(sidebarWidth), tabs \(tabBarFrame), window \(windowWidth).\n".utf8))
            }
            return aligned
        }
        func sidebarSplit(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2,
               (250...360).contains(split.arrangedSubviews[0].frame.width) { return split }
            return view.subviews.lazy.compactMap { sidebarSplit(in: $0) }.first
        }
        func tabContext(_ id: UUID) -> TerminalTabItem.ItemView? {
            func find(in view: NSView) -> TerminalTabItem.ItemView? {
                if let context = view as? TerminalTabItem.ItemView,
                   context.identifier?.rawValue == "terminal-tab-context-\(id.uuidString)" { return context }
                return view.subviews.lazy.compactMap { find(in: $0) }.first
            }
            guard let root = window.contentView?.superview else { return nil }
            return find(in: root)
        }
        func clickTab(_ id: UUID, close: Bool = false, secondary: Bool = false, control: Bool = false) -> Bool {
            guard let view = tabContext(id), view.bounds.width > 0 else { return false }
            let point = view.convert(NSPoint(x: close ? view.bounds.width - 13 : 60,
                                             y: view.bounds.midY), to: nil)
            for type: NSEvent.EventType in secondary ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: control ? [.control] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return false }
                NSApp.postEvent(event, atStart: false)
            }
            return true
        }
        func tabsStayStill(switchTabs: Bool = true) async -> Bool {
            try? await Task.sleep(for: .milliseconds(300))
            let ids = workspace.tabs.map(\.id)
            func frames() -> [CGRect] {
                ids.compactMap { id in
                    guard let view = tabContext(id) else { return nil }
                    return view.convert(view.bounds, to: nil)
                }
            }
            let initial = frames()
            guard initial.count == ids.count else { return false }
            for step in 0..<40 {
                if switchTabs && step.isMultiple(of: 10) { workspace.selectTab(ids[(step / 10) % ids.count]) }
                else { workspace.objectWillChange.send() }
                try? await Task.sleep(for: .milliseconds(30))
                let current = frames()
                guard current.count == initial.count,
                      zip(initial, current).allSatisfy({
                          abs($0.minX - $1.minX) <= 1 && abs($0.width - $1.width) <= 1
                      }) else {
                    FileHandle.standardError.write(Data(
                        "Visible tabs moved during selection or refresh: \(initial) -> \(current); sidebar \(sidebarWidth), tabs \(tabBarFrame), window \(windowWidth).\n".utf8))
                    return false
                }
            }
            return true
        }
        func activeTabVisible() -> Bool {
            guard let id = workspace.activeTab, let view = tabContext(id) else { return false }
            let frame = view.convert(view.bounds, to: nil)
            let visible = frame.minX >= tabBarFrame.minX - 1
                && frame.maxX <= tabBarFrame.maxX - 28
            if !visible {
                FileHandle.standardError.write(Data(
                    "The selected tab is clipped: \(frame), strip \(tabBarFrame).\n".utf8))
            }
            return visible
        }
        func useTabMenu(_ id: UUID, action: String, control: Bool = false,
                        completed: () -> Bool) async -> Bool {
            // SwiftUI moves hosted tab controls after selection/insertion.
            // Send events only once those controls reach their current frames.
            try? await Task.sleep(for: .milliseconds(300))
            guard let view = tabContext(id) else {
                FileHandle.standardError.write(Data("The tab's native context-menu view is missing.\n".utf8))
                return false
            }
            let tracking = TabMenuCheckState()
            let observer = NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
            ) { notification in
                MainActor.assumeIsolated {
                    guard let menu = notification.object as? NSMenu else { return }
                    let actionIndex = menu.indexOfItem(withTitle: action)
                    let belongsToTab = menu.items.map(\.title) == ["Duplicate", "Reconnect"]
                        && actionIndex >= 0
                        && (menu.items[actionIndex].target as? TerminalTabItem.ItemView) === view
                    let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
                        MainActor.assumeIsolated {
                            menu.cancelTracking()
                            if belongsToTab {
                                tracking.openedAction = true
                                menu.performActionForItem(at: actionIndex)
                            }
                        }
                    }
                    tracking.timers.append(timer)
                    RunLoop.main.add(timer, forMode: .eventTracking)
                    RunLoop.main.add(timer, forMode: .default)
                }
            }
            defer {
                NotificationCenter.default.removeObserver(observer)
                tracking.timers.forEach { $0.invalidate() }
            }
            guard clickTab(id, secondary: !control, control: control) else { return false }
            for _ in 0..<200 {
                if completed() { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            if !tracking.openedAction || !completed() {
                FileHandle.standardError.write(Data(
                    "Native \(action) check failed: menu opened \(tracking.openedAction), action completed \(completed()).\n".utf8))
            }
            return tracking.openedAction && completed()
        }
        func duplicateUsingMenu(_ id: UUID, control: Bool = false) async -> Bool {
            let count = workspace.tabs.count
            return await useTabMenu(id, action: "Duplicate", control: control) {
                workspace.tabs.count == count + 1
            }
        }
        func reconnectUsingMenu(_ id: UUID, control: Bool = false) async -> Bool {
            guard let before = workspace.tabs.first(where: { $0.id == id }) else { return false }
            let otherPaneIDs = workspace.tabs.filter { $0.id != id }.flatMap { $0.panes.map(\.id) }
            let tabIDs = workspace.tabs.map(\.id)
            guard await useTabMenu(id, action: "Reconnect", control: control, completed: {
                workspace.tabs.first(where: { $0.id == id })?.panes.first?.id != before.panes.first?.id
            }), let after = workspace.selectedTab else { return false }
            return workspace.tabs.map(\.id) == tabIDs && after.id == id
                && after.profile == before.profile && after.kind == before.kind
                && after.sideBySide == before.sideBySide
                && after.panes.map(\.command) == before.panes.map(\.command)
                && after.panes.allSatisfy { !$0.processExited }
                && Set(after.panes.map(\.id)).isDisjoint(with: before.panes.map(\.id))
                && workspace.tabs.filter { $0.id != id }.flatMap { $0.panes.map(\.id) } == otherPaneIDs
        }
        guard capture(output) else { exit(1) }
        workspace.openForwardings()
        try? await Task.sleep(for: .milliseconds(400))
        guard capture((output as NSString).deletingPathExtension + "-forwarding.png") else { exit(1) }
        workspace.closeForwardings()
        try? await Task.sleep(for: .milliseconds(400))
        let welcome = (output as NSString).deletingPathExtension + "-welcome.png"
        guard !workspace.canFindSessions, capture(welcome) else { exit(1) }
        workspace.connectHost()
        for _ in 0..<100 {
            if workspace.canFindSessions { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard workspace.canFindSessions, workspace.tabs.isEmpty else { exit(1) }
        workspace.browse()
        for _ in 0..<100 {
            if workspace.hasBrowsed { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(300))
        guard workspace.sessions.count == 4,
              capture((output as NSString).deletingPathExtension + "-host.png") else { exit(1) }
        workspace.toggleSessionsExpansion()
        try? await Task.sleep(for: .milliseconds(300))
        guard !workspace.sessionsExpanded, workspace.sessions.count == 4,
              capture((output as NSString).deletingPathExtension + "-sessions-collapsed.png") else { exit(1) }
        workspace.browse()
        for _ in 0..<100 {
            if !workspace.browsing { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard !workspace.sessionsExpanded else { exit(1) }
        workspace.toggleSessionsExpansion()
        try? await Task.sleep(for: .milliseconds(300))
        guard workspace.sessionsExpanded,
              capture((output as NSString).deletingPathExtension + "-sessions-expanded.png") else { exit(1) }
        workspace.openHost(workspace.profiles[0].id)
        try? await Task.sleep(for: .milliseconds(300))
        guard !workspace.canFindSessions, workspace.sessions.isEmpty,
              capture((output as NSString).deletingPathExtension + "-other-host.png") else { exit(1) }
        workspace.toggleHostExpansion(workspace.profiles[0].id)
        try? await Task.sleep(for: .milliseconds(300))
        guard workspace.expandedHostID == nil,
              capture((output as NSString).deletingPathExtension + "-collapsed.png") else { exit(1) }
        workspace.openFiles()
        try? await Task.sleep(for: .milliseconds(300))
        guard workspace.showingFiles, workspace.fileBrowser.choosingHost,
              capture((output as NSString).deletingPathExtension + "-files.png") else { exit(1) }
        workspace.fileBrowser.select(workspace.profiles[1])
        workspace.selectHost(workspace.profiles[0].id)
        try? await Task.sleep(for: .milliseconds(300))
        guard workspace.files?.profile == workspace.profiles[1],
              capture((output as NSString).deletingPathExtension + "-files-ssm.png") else { exit(1) }
        workspace.openTerminal(title: "Game workspace")
        try? await Task.sleep(for: .milliseconds(600))
        guard workspace.selectedTab?.title == "Game workspace",
              tabsAlignWithWorkspace(),
              capture((output as NSString).deletingPathExtension + "-terminal-tab.png") else { exit(1) }
        workspace.openTerminal(title: "Studio", arguments: ["attach", "$0"])
        let tmuxTab = workspace.selectedTab!
        guard await tabsStayStill() else { exit(1) }
        guard let stabilityContent = window.contentView,
              let stabilitySplit = sidebarSplit(in: stabilityContent) else { exit(1) }
        for width in [1280.0, 1120, 940] {
            window.setContentSize(NSSize(width: width, height: 740))
            for sidebar in [280.0, 350] {
                stabilitySplit.setPosition(sidebar, ofDividerAt: 0)
                guard await tabsStayStill(switchTabs: false) else { exit(1) }
            }
        }
        window.setContentSize(NSSize(width: 1280, height: 740))
        stabilitySplit.setPosition(280, ofDividerAt: 0)
        workspace.selectTab(workspace.tabs[0].id)
        try? await Task.sleep(for: .milliseconds(300))
        guard await duplicateUsingMenu(tmuxTab.id) else { exit(1) }
        try? await Task.sleep(for: .milliseconds(600))
        guard let duplicated = workspace.selectedTab, duplicated.kind == .tmux,
              duplicated.id != tmuxTab.id, duplicated.panes[0].id != tmuxTab.panes[0].id,
              workspace.tabs[0].kind == .terminal, tabsAlignWithWorkspace(),
              capture((output as NSString).deletingPathExtension + "-terminal-duplicate.png") else { exit(1) }
        guard clickTab(tmuxTab.id) else { exit(1) }
        try? await Task.sleep(for: .milliseconds(200))
        guard workspace.activeTab == tmuxTab.id else {
            FileHandle.standardError.write(Data("Normal tab selection was blocked by the context-menu view.\n".utf8))
            exit(1)
        }
        guard clickTab(duplicated.id, close: true) else { exit(1) }
        try? await Task.sleep(for: .milliseconds(200))
        guard !workspace.tabs.contains(where: { $0.id == duplicated.id }) else {
            FileHandle.standardError.write(Data("The tab close button was blocked by the context-menu view.\n".utf8))
            exit(1)
        }
        let shellTab = workspace.tabs[0]
        guard await duplicateUsingMenu(shellTab.id, control: true),
              let shellCopy = workspace.selectedTab, shellCopy.kind == .terminal,
              shellCopy.id != shellTab.id, shellCopy.profile == shellTab.profile else { exit(1) }
        workspace.closeTab(shellCopy.id)
        workspace.selectTab(shellTab.id)
        workspace.terminalExited(tab: tmuxTab.id, pane: tmuxTab.activePane)
        guard await reconnectUsingMenu(tmuxTab.id),
              await reconnectUsingMenu(shellTab.id, control: true) else { exit(1) }
        try? await Task.sleep(for: .milliseconds(600))
        guard capture((output as NSString).deletingPathExtension + "-terminal-reconnect.png") else { exit(1) }
        for title in ["API development", "A long running development workspace", "Tools"] {
            workspace.openTerminal(title: title)
        }
        try? await Task.sleep(for: .milliseconds(600))
        guard tabsAlignWithWorkspace(), activeTabVisible(),
              await tabsStayStill(switchTabs: false),
              capture((output as NSString).deletingPathExtension + "-terminal-tabs.png") else { exit(1) }
        guard let content = window.contentView, let split = sidebarSplit(in: content) else { exit(1) }
        split.setPosition(350, ofDividerAt: 0)
        try? await Task.sleep(for: .milliseconds(500))
        guard sidebarWidth >= 348, tabsAlignWithWorkspace(), activeTabVisible(),
              await tabsStayStill(switchTabs: false),
              capture((output as NSString).deletingPathExtension + "-terminal-tabs-sidebar-wide.png") else { exit(1) }
        window.setContentSize(NSSize(width: 940, height: 640))
        try? await Task.sleep(for: .milliseconds(500))
        guard tabsAlignWithWorkspace(), activeTabVisible(),
              await tabsStayStill(switchTabs: false),
              capture((output as NSString).deletingPathExtension + "-terminal-tabs-compact.png") else { exit(1) }
        split.setPosition(350, ofDividerAt: 0)
        try? await Task.sleep(for: .milliseconds(500))
        guard sidebarWidth >= 348, tabsAlignWithWorkspace(), activeTabVisible(),
              await tabsStayStill(switchTabs: false),
              capture((output as NSString).deletingPathExtension + "-terminal-tabs-compact-sidebar-wide.png") else { exit(1) }
        workspace.selectTab(workspace.tabs[0].id)
        try? await Task.sleep(for: .milliseconds(400))
        guard workspace.selectedTab?.title == "Game workspace", activeTabVisible(),
              await tabsStayStill(switchTabs: false),
              capture((output as NSString).deletingPathExtension + "-terminal-tabs-first.png") else { exit(1) }
        while let tab = workspace.tabs.first { workspace.closeTab(tab.id) }
        try? await Task.sleep(for: .milliseconds(400))
        guard workspace.tabs.isEmpty,
              capture((output as NSString).deletingPathExtension + "-terminal-tabs-closed.png") else { exit(1) }
        try? Data("Host, tmux, Files, titlebar alignment, idle/refresh tab stability, selected-tab visibility, native Duplicate/Reconnect menus, right-click/Control-click, tab selection/close and terminal/tmux icons UI checks passed.\n".utf8)
            .write(to: URL(fileURLWithPath: output + ".passed"))
        exit(0)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        brandItem.withoutToolbarGlass()
        if workspace.tabs.isEmpty {
            contextItem.withoutToolbarGlass()
        }
        actionItems.withoutToolbarGlass()
    }

    private var actionItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { workspace.openForwardings() } label: { Label("Port Forwarding", systemImage: "arrow.left.arrow.right") }
                .help("Port forwarding (⇧⌘P)")
            Button { workspace.openFiles() } label: { Label("Files", systemImage: "folder") }
                .help("Open files (⇧⌘F)")
            if workspace.tabs.isEmpty {
                Button { workspace.openTerminal() } label: { Label("New Terminal Tab", systemImage: "plus") }
                    .disabled(workspace.selectedProfile == nil)
                    .help("New terminal tab (⌘T)")
            }
            Button { workspace.splitTerminal(sideBySide: true) } label: {
                Label("Split Right", systemImage: "rectangle.split.2x1")
            }
            .disabled(workspace.selectedTab == nil || workspace.selectedTab!.panes.count >= 4)
            .help("Split right (⌘D)")
            Button { workspace.splitTerminal(sideBySide: false) } label: {
                Label("Split Down", systemImage: "rectangle.split.1x2")
            }
            .disabled(workspace.selectedTab == nil || workspace.selectedTab!.panes.count >= 4)
            .help("Split down (⇧⌘D)")
        }
    }

    private var brandItem: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    Image(systemName: "terminal.fill").font(.system(size: 14)).foregroundStyle(Workbench.accent)
                    Text("RMux").font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 6).frame(height: 28)
                .frame(width: max(90, sidebarWidth - titlebarLeading), alignment: .leading)
                if !workspace.tabs.isEmpty {
                    tabBar
                        .frame(width: tabBarWidth, height: 28)
                        .clipped()
                        .background(WindowFrameReader(sidebarWidth: sidebarWidth, windowWidth: windowWidth) {
                            // Measurements are diagnostic only; feeding them
                            // back into scrolling can cause repeated offsets.
                            if CommandLine.arguments.contains("--ui-check") { tabBarFrame = $0 }
                        })
                }
            }
            .fixedSize()
            .background(WindowFrameReader(sidebarWidth: sidebarWidth, windowWidth: windowWidth) {
                titlebarLeading = $0.minX
            })
        }
    }

    private var contextItem: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Group {
                if workspace.showingForwardings {
                    Text("Port Forwarding")
                } else if workspace.showingFiles {
                    Text("Files")
                } else if let preview = workspace.preview {
                    Text("\(preview.session.name)  /  \(preview.profile.connectionSummary)")
                } else if let profile = workspace.selectedProfile {
                    Text("\(profile.displayName)  /  \(profile.shellLabel)")
                } else {
                    Text("Remote workspace")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 12).frame(maxWidth: 420).frame(height: 28)
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                sectionLabel("HOSTS")
                Spacer()
                Button { addHost() } label: { Image(systemName: "plus") }
                    .buttonStyle(.plain).help("Add host").accessibilityLabel("Add host")
            }.padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 10)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(workspace.profiles) { profile in hostRow(profile) }
                    if workspace.profiles.isEmpty {
                        Button(action: addHost) {
                            Label("Add your first host", systemImage: "plus.circle")
                                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        }.buttonStyle(.plain).foregroundStyle(Workbench.accent)
                    }
                }.padding(.horizontal, 8)
            }

            Divider().overlay(Workbench.line)
            Button { workspace.openFiles() } label: {
                HStack(spacing: 11) {
                    Image(systemName: "folder").font(.system(size: 17)).foregroundStyle(Workbench.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Files").font(.system(size: 12, weight: .medium))
                        Text("Local ↔ Remote · SSH & SSM").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                }.padding(.horizontal, 16).frame(height: 64).contentShape(Rectangle())
                    .background(workspace.showingFiles ? Workbench.raised : .clear)
            }.buttonStyle(.plain).help("Files (⇧⌘F)")
            Divider().overlay(Workbench.line)
            Button { workspace.openForwardings() } label: {
                HStack(spacing: 11) {
                    Image(systemName: "arrow.left.arrow.right").font(.system(size: 17))
                        .foregroundStyle(Workbench.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Port Forwarding").font(.system(size: 12, weight: .medium))
                        Text("Saved rules · SSH & SSM").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary)
                }.padding(.horizontal, 16).frame(height: 64).contentShape(Rectangle())
                    .background(workspace.showingForwardings ? Workbench.raised : .clear)
            }.buttonStyle(.plain).help("Port forwarding (⇧⌘P)")
        }
        .background(Workbench.sidebar)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold, design: .monospaced))
            .tracking(1.8).foregroundStyle(.secondary)
    }

    private func addHost() { editingProfile = HostProfile(name: "", destination: "") }

    private func hostRow(_ profile: HostProfile) -> some View {
        let selected = workspace.selectedHostID == profile.id && !workspace.showingForwardings && !workspace.showingFiles
        let expanded = workspace.expandedHostID == profile.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button { workspace.openHost(profile.id) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: profile.connectionType == .ssm ? "cloud" : "server.rack")
                            .font(.system(size: 17)).foregroundStyle(selected ? Workbench.accent : .secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.displayName).font(.system(size: 13, weight: .medium))
                            Text("\(profile.shellLabel) · \(profile.connectionSummary)")
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                        Circle().fill(connectionColor(profile)).frame(width: 5, height: 5)
                            .help(workspace.connectionState(for: profile).label)
                    }.padding(10).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture(count: 2).onEnded { workspace.toggleHostExpansion(profile.id) })
                .help("Click to select · Double-click to expand or collapse")
                .contextMenu {
                    Button("Edit Host…") { editingProfile = profile }
                    Button("Open in Files") { workspace.openFiles(profile: profile) }
                    if workspace.connectionState(for: profile) != .disconnected {
                        Button("Disconnect") { workspace.disconnectHost(profile.id) }
                            .help("Stop checking this host. Open terminals, files and forwarding keep running.")
                    }
                    Button("Remove Host", role: .destructive) { workspace.removeProfile(profile.id) }
                }
                Button { workspace.toggleHostExpansion(profile.id) } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9)).foregroundStyle(.secondary).frame(width: 28, height: 48)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).help(expanded ? "Collapse host" : "Expand host")
                    .accessibilityLabel(expanded ? "Collapse \(profile.displayName)" : "Expand \(profile.displayName)")
            }.background(selected ? Workbench.raised : .clear, in: RoundedRectangle(cornerRadius: 7))
            if expanded { hostContents(profile).padding(.leading, 22).padding(.trailing, 4).padding(.bottom, 12) }
        }
    }

    private func hostContents(_ profile: HostProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if workspace.connectionState(for: profile) == .connecting {
                    ProgressView().controlSize(.mini)
                } else {
                    Circle().fill(connectionColor(profile)).frame(width: 5, height: 5)
                }
                Text(workspace.connectionState(for: profile).label).font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if workspace.connectionState(for: profile) != .connected {
                    Button(workspace.connectionState(for: profile) == .failed ? "Retry" : "Connect") {
                        workspace.connectHost()
                    }
                    .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Workbench.accent).disabled(workspace.connectingHosts.contains(profile.id))
                }
            }.padding(.top, 10)
            sidebarAction("Terminal", systemImage: "terminal") { workspace.openTerminal() }
            Divider().overlay(Workbench.line)
            hostSessions
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) { Workbench.line.frame(width: 1) }
    }

    private func sidebarAction(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage).font(.system(size: 12))
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var hostSessions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Button { workspace.toggleSessionsExpansion() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: workspace.sessionsExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        Image(systemName: "rectangle.stack").foregroundStyle(Workbench.accent)
                        Text("Tmux Sessions").font(.system(size: 12, weight: .medium))
                        if workspace.hasBrowsed {
                            Text("\(workspace.sessions.count)")
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                        Spacer(minLength: 0)
                    }.frame(minHeight: 26).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(workspace.sessionsExpanded ? "Collapse tmux sessions" : "Expand tmux sessions")
                .accessibilityLabel("Tmux Sessions")
                .accessibilityValue(workspace.sessionsExpanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("tmux-session-disclosure")
                if workspace.browsing { ProgressView().controlSize(.mini) }
                Button { workspace.browse() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(!workspace.canFindSessions || workspace.browsing)
                    .help("Find sessions on this host (⌘R)").accessibilityLabel("Find sessions")
            }
            if workspace.sessionsExpanded {
                if let profile = workspace.selectedProfile {
                    Text(profile.socketKind == .standard ? "Current remote user · default socket" : "Current remote user · \(profile.socket)")
                        .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
                if let error = workspace.error { connectionError(error) }
                if !workspace.sessions.isEmpty {
                    TextField("Filter sessions", text: $workspace.search)
                        .textFieldStyle(.roundedBorder).controlSize(.small)
                    VStack(spacing: 4) {
                        ForEach(workspace.filteredSessions) { session in sessionRow(session) }
                    }
                    if workspace.filteredSessions.isEmpty {
                        Text("No matching sessions").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    sessionEmptyState
                }
                if let date = workspace.refreshedAt {
                    HStack(spacing: 4) {
                        Text("Updated")
                        Text(date, style: .time)
                    }.font(.system(size: 10)).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func connectionColor(_ profile: HostProfile) -> Color {
        switch workspace.connectionState(for: profile) {
        case .connected: return Workbench.accent
        case .failed: return .orange
        case .connecting: return .yellow
        case .disconnected: return .gray.opacity(0.5)
        }
    }

    @ViewBuilder
    private var sessionEmptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            if workspace.selectedProfile == nil {
                Text("Your remote work, in one place.").font(.callout).foregroundStyle(.secondary)
            } else if workspace.browsing {
                Text("Looking for remote sessions…").font(.callout).foregroundStyle(.secondary)
            } else if workspace.hasBrowsed, workspace.error == nil {
                Text("No tmux sessions found.").font(.callout)
                Text("Open a terminal to start a session with tmux new -s work, then refresh.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if workspace.error == nil {
                Text("Discover sessions on this host.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Find Sessions") { workspace.browse() }.controlSize(.small)
                    .disabled(!workspace.canFindSessions)
                if !workspace.canFindSessions {
                    Text("Connect this host to find sessions.").font(.caption).foregroundStyle(.tertiary)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func connectionError(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Couldn't load sessions", systemImage: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.orange)
            ScrollView {
                Text(message).font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 100)
            Text(workspace.selectedProfile?.connectionType == .ssm
                 ? "Check your AWS profile and SSM permissions. If an SSO token has expired, refresh your profile's login. Sessions belong to the SSM Run As user."
                 : "For host verification or authentication, open SSH first and follow the prompts. Session discovery uses an SSH key or agent.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Open \(workspace.selectedProfile?.shellLabel ?? "Terminal")") { workspace.openTerminal() }
                Button("Retry") { workspace.browse() }.disabled(workspace.browsing || !workspace.canFindSessions)
            }.controlSize(.small)
        }.padding(12).background(.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .padding(.bottom, 4)
    }

    private func sessionRow(_ session: Session) -> some View {
        let selected = workspace.preview?.session.id == session.id
            && workspace.preview?.profile.id == workspace.selectedHostID
        return HStack(spacing: 6) {
            Button {
                if let pane = session.focusedPane { workspace.showPreview(pane, session: session) }
                else { workspace.attach(session) }
            } label: {
                HStack(spacing: 9) {
                    SessionProgramIcon(program: session.program)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.name).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(selected ? Workbench.accent : .primary)
                        if let pane = session.focusedPane, !pane.cwd.isEmpty {
                            Text(pane.cwd).font(.system(size: 10)).foregroundStyle(.tertiary)
                                .truncationMode(.head)
                        }
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                    if session.paneCount > 1 {
                        Text("\(session.paneCount)").font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary).help("\(session.paneCount) panes · More actions to preview each pane")
                    }
                    if session.attachedClients > 0 {
                        Circle().fill(Workbench.accent).frame(width: 4, height: 4)
                            .help("\(session.attachedClients) attached clients")
                    }
                }
                .padding(.vertical, 10).padding(.leading, 9).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(session.program.label) · Click to preview \(session.name)")
            .accessibilityLabel("Preview \(session.name), \(session.program.label)")
            if session.paneCount > 1 {
                Menu { sessionActions(session) } label: {
                    Image(systemName: "ellipsis").frame(width: 18, height: 30).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Session actions and pane previews").accessibilityLabel("More actions for \(session.name)")
            }
            Button { workspace.attach(session) } label: {
                Image(systemName: "arrow.up.right.square")
                    .frame(width: 22, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Workbench.accent)
            .help("Open \(session.name)").accessibilityLabel("Open \(session.name)")
        }
        .padding(.trailing, 5)
        .background(selected ? Workbench.accent.opacity(0.09) : Workbench.raised.opacity(0.5),
                    in: RoundedRectangle(cornerRadius: 7))
        .contextMenu { sessionActions(session) }
    }

    @ViewBuilder
    private func sessionActions(_ session: Session) -> some View {
        Button("Open Session") { workspace.attach(session) }
        if let pane = session.focusedPane {
            Button("Preview Active Pane") { workspace.showPreview(pane, session: session) }
        }
        if session.paneCount > 1 {
            Divider()
            ForEach(session.windows) { window in
                ForEach(window.panes) { pane in
                    Button {
                        workspace.showPreview(pane, session: session)
                    } label: {
                        Text("Preview \(window.index): \(window.name) · \(pane.label)")
                    }.help(pane.cwd)
                }
            }
        }
    }

    private var terminalArea: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(workspace.tabs) { tab in
                    let selected = workspace.activeTab == tab.id && workspace.preview == nil && !workspace.showingFiles && !workspace.showingForwardings && !workspace.showingHost
                    TerminalGroupView(tab: tab, visible: selected,
                                      onFocus: { workspace.focusPane(tab: tab.id, pane: $0) },
                                      onClose: { workspace.closePane(tab: tab.id, pane: $0) },
                                      onExit: { workspace.terminalExited(tab: tab.id, pane: $0) })
                        .opacity(selected ? 1 : 0).allowsHitTesting(selected).accessibilityHidden(!selected)
                }
                if workspace.showingForwardings {
                    ForwardingView(store: workspace.forwardings, profiles: workspace.profiles,
                                   selectedHost: workspace.selectedHostID, onClose: workspace.closeForwardings)
                } else if workspace.showingFiles {
                    FileBrowserView(store: workspace.fileBrowser, profiles: workspace.profiles, onAddHost: addHost, onClose: workspace.closeFiles)
                } else if let preview = workspace.preview {
                    previewArea(preview)
                } else if workspace.showingHost || workspace.tabs.isEmpty {
                    if let profile = workspace.selectedProfile { hostOverview(profile) }
                    else { welcome }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !workspace.tabs.isEmpty && workspace.preview == nil && !workspace.showingFiles && !workspace.showingForwardings && !workspace.showingHost {
                statusBar
            }
        }.background(Workbench.background)
    }

    private var tabBar: some View {
        HStack(spacing: 5) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(workspace.tabs) { tab in
                            let selected = workspace.activeTab == tab.id && !workspace.showingFiles
                                && workspace.preview == nil && !workspace.showingForwardings && !workspace.showingHost
                            TerminalTabItem(tab: tab, selected: selected,
                                            onSelect: { workspace.selectTab(tab.id) },
                                            onClose: { workspace.closeTab(tab.id) },
                                            onDuplicate: { workspace.duplicateTab(tab.id) },
                                            onReconnect: { workspace.reconnectTab(tab.id) })
                            .frame(width: 190, height: 28)
                            .id(tab.id)
                        }
                    }.padding(.horizontal, 1)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .frame(height: 28).clipped()
                .task(id: TabScrollPosition(tab: workspace.activeTab, width: tabBarWidth, count: workspace.tabs.count)) {
                    await Task.yield()
                    guard !Task.isCancelled, let id = workspace.activeTab,
                          CGFloat(workspace.tabs.count) * 195 - 3 > tabBarWidth - 29 else { return }
                    // With no anchor, SwiftUI moves only enough to reveal a
                    // clipped tab, leaving already visible tabs in place.
                    scroll.scrollTo(id)
                }
            }
            Button { workspace.openTerminal() } label: { Image(systemName: "plus").frame(width: 24, height: 28) }
                .buttonStyle(.plain).disabled(workspace.selectedProfile == nil)
                .help("New terminal tab (⌘T)").accessibilityLabel("New terminal tab")
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: workspace.selectedTab?.kind.systemImage ?? "terminal").foregroundStyle(Workbench.accent)
            Text(workspace.selectedTab?.profile.connectionSummary ?? "")
            Spacer()
            Text("⌘T  new tab").foregroundStyle(.tertiary)
            Text("⌘D  split").foregroundStyle(.tertiary)
        }.font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).frame(height: 28)
            .background(Workbench.sidebar)
    }

    private func hostOverview(_ profile: HostProfile) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: profile.connectionType == .ssm ? "cloud" : "server.rack")
                    .font(.system(size: 27)).foregroundStyle(Workbench.accent)
                    .frame(width: 56, height: 56)
                    .background(Workbench.raised, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 5) {
                    Text(profile.displayName).font(.system(size: 26, weight: .semibold))
                    Text("\(profile.shellLabel) · \(profile.connectionSummary)")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }.frame(maxWidth: 580, alignment: .leading)
                .padding(.horizontal, 36).padding(.vertical, 24).frame(maxWidth: .infinity)
            Divider().overlay(Workbench.line)
            hostOverviewBody(profile)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Workbench.background)
    }

    private func hostOverviewBody(_ profile: HostProfile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 10) {
                        Circle().fill(connectionColor(profile)).frame(width: 6, height: 6)
                        Text(workspace.connectionState(for: profile).label)
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                        Spacer()
                        if workspace.connectionState(for: profile) != .connected {
                            Button(workspace.connectionState(for: profile) == .failed ? "Retry Connection" : "Connect") {
                                workspace.connectHost()
                            }
                            .buttonStyle(.borderedProminent).foregroundStyle(Workbench.background)
                            .disabled(workspace.connectingHosts.contains(profile.id))
                        }
                    }
                    if let message = workspace.connectionErrors[profile.id] {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Couldn't connect to this host").font(.system(size: 12, weight: .semibold))
                            ScrollView {
                                Text(message).font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.frame(maxHeight: 100)
                            Text(profile.connectionType == .ssm
                                 ? "Check your AWS login, region and SSM permissions."
                                 : "Check your SSH key or agent. For first-time host verification, open Terminal and follow the SSH prompts.")
                                .font(.caption).foregroundStyle(.secondary)
                        }.foregroundStyle(.orange).padding(14)
                            .background(.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                VStack(spacing: 1) {
                    hostTool("Terminal", subtitle: "Open a \(profile.shellLabel) terminal.", systemImage: "terminal") {
                        workspace.openTerminal()
                    }
                    hostTool("Open in Files", subtitle: "Browse and transfer files between this Mac and this host.", systemImage: "folder") {
                        workspace.openFiles(profile: profile)
                    }
                    hostTool("Tmux Sessions", subtitle: workspace.canFindSessions
                             ? (workspace.browsing ? "Finding sessions…" : "Find running sessions for this connection.")
                             : "Connect this host to find its running sessions.",
                             systemImage: "rectangle.stack", enabled: workspace.canFindSessions && !workspace.browsing) {
                        workspace.browse()
                    }
                }
                Text("Tmux sessions belong to this host's remote user and tmux socket. SSH and SSM may use different users on the same server.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(4)
                Divider()
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "arrow.left.arrow.right").foregroundStyle(Workbench.accent).padding(.top, 2)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Port Forwarding").font(.system(size: 12, weight: .medium))
                        Text("Save a rule with a host, then start it whenever you need it. No terminal tab required.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(3)
                        Button("Manage Forwarding Rules") { workspace.openForwardings() }
                            .buttonStyle(.link).font(.system(size: 11))
                    }
                }
            }.frame(maxWidth: 580, alignment: .leading).padding(36)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func hostTool(_ title: String, subtitle: String, systemImage: String,
                          enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage).font(.system(size: 18))
                    .foregroundStyle(enabled ? Workbench.accent : .gray).frame(width: 24)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.tertiary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle()).background(Workbench.raised.opacity(enabled ? 0.8 : 0.35))
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.55)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 25))
                Text("REMOTE, RESUMED.").font(.system(size: 11, weight: .medium, design: .monospaced)).tracking(3)
            }.foregroundStyle(Workbench.accent)
            VStack(alignment: .leading, spacing: 12) {
                Text("Pick up where\nyou left off.").font(.system(size: 44, weight: .medium)).tracking(-1.5)
                Text("Your hosts, tmux sessions, and terminals.\nOne native workspace.")
                    .font(.system(size: 15)).foregroundStyle(.secondary).lineSpacing(5)
            }
            HStack(spacing: 12) {
                if let profile = workspace.selectedProfile {
                    Button { workspace.openTerminal() } label: { Label("Open \(profile.shellLabel)", systemImage: "terminal") }
                        .buttonStyle(.borderedProminent).foregroundStyle(Workbench.background)
                    Button("Find Sessions") { workspace.browse() }.buttonStyle(.bordered).disabled(workspace.browsing || !workspace.canFindSessions)
                } else {
                    Button(action: addHost) { Label("Add a Host", systemImage: "plus") }
                        .buttonStyle(.borderedProminent).foregroundStyle(Workbench.background)
                }
            }.controlSize(.large)
            Divider().padding(.vertical, 8)
            VStack(alignment: .leading, spacing: 13) {
                shortcut("New terminal tab", keys: "⌘ T")
                shortcut("Split terminal", keys: "⌘ D")
                shortcut("Discover tmux sessions", keys: "⌘ R")
            }
        }.frame(maxWidth: 440, alignment: .leading).padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func shortcut(_ label: String, keys: String) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer()
            Text(keys).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
        }
    }

    private func previewArea(_ preview: PanePreview) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                sectionLabel("PANE PREVIEW")
                Spacer()
                Button {
                    workspace.attach(preview.session)
                } label: {
                    Label("Open Session", systemImage: "arrow.up.right.square")
                }
                .foregroundStyle(Workbench.accent)
                .help("Attach to \(preview.session.name)")
                Button(action: workspace.refreshPreview) { Image(systemName: "arrow.clockwise") }
                    .help("Refresh preview").accessibilityLabel("Refresh preview")
                Button(action: workspace.closePreview) { Image(systemName: "xmark") }
                    .help("Close preview").accessibilityLabel("Close preview")
            }.buttonStyle(.plain).padding(14)
            VStack(alignment: .leading, spacing: 5) {
                Text(preview.pane.label).font(.system(size: 13, weight: .medium, design: .monospaced))
                Text(preview.profile.connectionSummary).font(.caption).foregroundStyle(Workbench.accent)
                Text(preview.pane.cwd).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("PID \(preview.pane.pid) · last 80 lines").font(.caption2).foregroundStyle(.tertiary)
            }.padding(.horizontal, 14).padding(.bottom, 14)
            Divider()
            if let error = preview.error {
                Text(error).font(.system(size: 11, design: .monospaced)).foregroundStyle(.orange)
                    .textSelection(.enabled).padding(14)
            } else if let content = preview.output {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: content.isEmpty ? "No output" : content)
                        .font(.system(size: 11, design: .monospaced)).lineSpacing(3)
                        .textSelection(.enabled).fixedSize(horizontal: true, vertical: true).padding(14)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ProgressView().controlSize(.small).padding(14)
            }
            Spacer(minLength: 0)
        }.background(Workbench.sidebar)
    }
}

@MainActor
private final class TabMenuCheckState {
    var openedAction = false
    var timers: [Timer] = []
}

/// Use native controls for both tab buttons and their context menu so secondary
/// clicks are handled by the same AppKit view inside the window toolbar.
private struct TerminalTabItem: NSViewRepresentable {
    let tab: TerminalTab
    let selected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onDuplicate: () -> Void
    let onReconnect: () -> Void

    func makeNSView(context: Context) -> ItemView { ItemView() }

    static func dismantleNSView(_ view: ItemView, coordinator: ()) {
        view.stopMonitoring()
    }

    func updateNSView(_ view: ItemView, context: Context) {
        view.identifier = NSUserInterfaceItemIdentifier("terminal-tab-context-\(tab.id.uuidString)")
        view.onSelect = onSelect
        view.onClose = onClose
        view.onDuplicate = onDuplicate
        view.onReconnect = onReconnect
        view.update(tab: tab, selected: selected)
    }

    final class ItemView: NSView {
        var onSelect: () -> Void = {}
        var onClose: () -> Void = {}
        var onDuplicate: () -> Void = {}
        var onReconnect: () -> Void = {}
        private let selectButton = TabButton()
        private let closeButton = TabButton()
        private let countLabel = CountLabel(labelWithString: "")
        private var contextMonitor: Any?
        private var presentation: Presentation?

        private struct Presentation: Equatable {
            let title: String
            let kind: TerminalTabKind
            let connection: String
            let paneCount: Int
            let selected: Bool
        }

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var intrinsicContentSize: NSSize { NSSize(width: 190, height: 28) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = 6
            layer?.borderWidth = 1
            for button in [selectButton, closeButton] {
                button.isBordered = false
                button.focusRingType = .none
                button.target = self
                button.onContextMenu = { [weak self] event in self?.rightMouseDown(with: event) }
                addSubview(button)
            }
            selectButton.action = #selector(selectTab(_:))
            selectButton.alignment = .left
            selectButton.imagePosition = .imageLeading
            selectButton.cell?.lineBreakMode = .byTruncatingTail
            selectButton.cell?.usesSingleLineMode = true
            closeButton.action = #selector(closeTab(_:))
            closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .regular))
            closeButton.contentTintColor = .secondaryLabelColor
            countLabel.font = .systemFont(ofSize: 11)
            countLabel.textColor = .secondaryLabelColor
            countLabel.alignment = .right
            countLabel.setAccessibilityElement(false)
            addSubview(countLabel)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            // NSToolbar handles secondary clicks before forwarding them to its
            // embedded controls. Intercept only events that hit this tab.
            contextMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                      let root = window.contentView?.superview else { return event }
                var hit = root.hitTest(root.convert(event.locationInWindow, from: nil))
                while let view = hit {
                    if view === self {
                        self.rightMouseDown(with: event)
                        return nil
                    }
                    hit = view.superview
                }
                return event
            }
        }

        func stopMonitoring() {
            if let contextMonitor { NSEvent.removeMonitor(contextMonitor) }
            contextMonitor = nil
        }

        func update(tab: TerminalTab, selected: Bool) {
            let next = Presentation(title: tab.title, kind: tab.kind,
                                    connection: tab.profile.connectionSummary,
                                    paneCount: tab.panes.count, selected: selected)
            guard next != presentation else { return }
            presentation = next
            selectButton.attributedTitle = NSAttributedString(string: tab.title, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor
            ])
            selectButton.image = NSImage(systemSymbolName: tab.kind.systemImage, accessibilityDescription: tab.kind.label)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
            selectButton.contentTintColor = NSColor(Workbench.accent)
            selectButton.setAccessibilityLabel("Select \(tab.kind.label): \(tab.title)")
            closeButton.setAccessibilityLabel("Close \(tab.title)")
            countLabel.stringValue = tab.panes.count > 1 ? "\(tab.panes.count)" : ""
            countLabel.isHidden = tab.panes.count <= 1
            toolTip = "\(tab.kind.label) · \(tab.title) · \(tab.profile.connectionSummary)"
            layer?.backgroundColor = NSColor(selected ? Workbench.raised : Workbench.sidebar).cgColor
            layer?.borderColor = NSColor(selected ? Workbench.accent.opacity(0.4) : Workbench.line).cgColor
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let countWidth: CGFloat = countLabel.isHidden ? 0 : 20
            selectButton.frame = NSRect(x: 9, y: 0, width: max(0, bounds.width - 36 - countWidth), height: bounds.height)
            closeButton.frame = NSRect(x: bounds.width - 23, y: 0, width: 20, height: bounds.height)
            countLabel.frame = NSRect(x: bounds.width - 46, y: 6, width: 16, height: 16)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            let duplicate = NSMenuItem(title: "Duplicate", action: #selector(duplicateTab(_:)), keyEquivalent: "")
            duplicate.target = self
            duplicate.image = NSImage(systemSymbolName: "plus.square.on.square", accessibilityDescription: nil)
            menu.addItem(duplicate)
            let reconnect = NSMenuItem(title: "Reconnect", action: #selector(reconnectTab(_:)), keyEquivalent: "")
            reconnect.target = self
            reconnect.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            reconnect.toolTip = "Restart this tab's connections. tmux reattaches to the existing session."
            menu.addItem(reconnect)
            return menu
        }

        override func rightMouseDown(with event: NSEvent) {
            guard let menu = menu(for: event) else { return }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
            else { onSelect() }
        }

        @objc private func selectTab(_ sender: NSButton) { onSelect() }
        @objc private func closeTab(_ sender: NSButton) { onClose() }
        @objc private func duplicateTab(_ sender: NSMenuItem) { onDuplicate() }
        @objc private func reconnectTab(_ sender: NSMenuItem) { onReconnect() }
    }

    final class TabButton: NSButton {
        var onContextMenu: (NSEvent) -> Void = { _ in }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func rightMouseDown(with event: NSEvent) { onContextMenu(event) }
        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { onContextMenu(event) }
            else { super.mouseDown(with: event) }
        }
    }

    final class CountLabel: NSTextField {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Toolbar and split content use separate view hierarchies; compare their frames
/// in window coordinates so the tabs track the actual sidebar divider.
private struct WindowFrameReader: NSViewRepresentable {
    // Explicit layout inputs also refresh probes whose ancestors move while
    // their own local frames stay unchanged.
    let sidebarWidth: CGFloat
    let windowWidth: CGFloat
    let onChange: (CGRect) -> Void

    func makeNSView(context: Context) -> FrameView { FrameView(onChange: onChange) }
    func updateNSView(_ view: FrameView, context: Context) {
        view.onChange = onChange
        // A toolbar ancestor can move without changing this view's local frame.
        DispatchQueue.main.async { [weak view] in view?.reportFrame() }
    }

    final class FrameView: NSView {
        var onChange: (CGRect) -> Void
        private var lastFrame: CGRect?

        init(onChange: @escaping (CGRect) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); reportFrame() }
        override func layout() { super.layout(); reportFrame() }
        override func setFrameOrigin(_ point: NSPoint) { super.setFrameOrigin(point); reportFrame() }
        override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); reportFrame() }

        func reportFrame() {
            guard window != nil else { return }
            let frame = convert(bounds, to: nil)
            guard frame != lastFrame else { return }
            lastFrame = frame
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.lastFrame == frame else { return }
                self.onChange(frame)
            }
        }
    }
}

private struct TabScrollPosition: Equatable {
    let tab: UUID?
    let width: CGFloat
    let count: Int
}

private struct SessionProgramIcon: View {
    let program: SessionProgram

    private var color: Color {
        switch program {
        case .claude: return Color(red: 0.87, green: 0.64, blue: 0.47)
        case .codex: return Workbench.accent
        case .node: return Color(red: 0.53, green: 0.75, blue: 0.45)
        case .other: return .secondary
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.1))
            switch program {
            case .claude:
                Image(systemName: "sun.max").font(.system(size: 15, weight: .medium))
            case .codex:
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 13, weight: .medium))
            case .node:
                Image(systemName: "hexagon").font(.system(size: 19, weight: .medium))
                Text("N").font(.system(size: 9, weight: .semibold, design: .monospaced))
            case .other:
                Image(systemName: "terminal").font(.system(size: 14))
            }
        }
        .foregroundStyle(color).frame(width: 28, height: 28)
        .help(program.label).accessibilityLabel(program.label)
    }
}

private struct HostEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var profile: HostProfile
    let onSave: (HostProfile) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Host connection").font(.title2.weight(.semibold))
                Text("Connect with SSH or AWS Session Manager.").foregroundStyle(.secondary)
            }
            Form {
                TextField("Display name", text: $profile.name, prompt: Text("Development"))
                Picker("Connection", selection: $profile.connectionType) {
                    ForEach(HostProfile.ConnectionType.allCases, id: \.self) { kind in
                        Text(kind == .ssm ? "AWS SSM" : "SSH").tag(kind)
                    }
                }
                if profile.connectionType == .ssm {
                    TextField("Instance ID", text: $profile.destination, prompt: Text("i-0123456789abcdef0"))
                    TextField("AWS Region", text: $profile.awsRegion, prompt: Text("Use AWS configuration"))
                    TextField("AWS profile", text: $profile.awsProfile, prompt: Text("Default credential chain"))
                } else {
                    TextField("SSH destination", text: $profile.destination, prompt: Text("devbox or user@host"))
                    HStack {
                        TextField("Identity file", text: Binding(
                            get: { profile.identityFile ?? "" },
                            set: { profile.identityFile = $0.isEmpty ? nil : $0 }
                        ), prompt: Text("Optional private key path"))
                        Button("Choose…", action: chooseIdentityFile)
                    }
                }
                Picker("tmux socket", selection: $profile.socketKind) {
                    ForEach(HostProfile.SocketKind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }
                if profile.socketKind != .standard {
                    TextField(profile.socketKind == .name ? "Socket name" : "Socket path", text: $profile.socket)
                }
            }.formStyle(.grouped)
            Text(profile.connectionType == .ssm
                 ? "Connects directly using the AWS SDK. No AWS CLI or Session Manager plugin required. Uses your AWS profile and existing credentials. Requires an online managed Linux or macOS node. SSM Run As settings select the OS user. File browsing and transfer require python3 and openssh-sftp-server on the node; no SSH listener or key is needed."
                 : "Choose a private key file, or use the keys in ~/.ssh/config. Jump hosts, ports, and host verification follow OpenSSH. To accept a host key, open an SSH tab first.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Host") { onSave(profile); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(!profile.isValid)
            }
        }.padding(24).frame(width: 500).preferredColorScheme(.dark)
    }

    private func chooseIdentityFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose SSH private key"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.begin { response in
            if response == .OK, let url = panel.url { profile.identityFile = url.path }
        }
    }
}
