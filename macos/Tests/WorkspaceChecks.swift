import Foundation

@main
struct WorkspaceChecks {
    @MainActor
    static func main() async throws {
        let suite = "rmux-checks-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(" old-devbox \n", forKey: "sshHost")
        func makeFiles() -> FilesStore {
            let local = FilePane(listing: FileListing(path: "/local", entries: []), load: {
                FileListing(path: $0, entries: [])
            })
            return FilesStore(local: local) { profile, local in
                FileWorkspace(profile: profile, local: local,
                              remote: FilePane(profile: profile, listing: FileListing(path: "/remote", entries: []),
                                               load: { FileListing(path: $0, entries: []) }))
            }
        }
        let workspace = Workspace(defaults: defaults, terminalCommand: { profile, arguments in
            (profile.arguments + arguments).joined(separator: "|")
        }, checkConnection: { _ in }, fileBrowser: makeFiles())
        precondition(workspace.profiles.count == 1)
        precondition(workspace.selectedProfile?.destination == "old-devbox", "Migrate the original GUI host.")

        var first = HostProfile(name: " Development ", destination: " builder ", socketKind: .name,
                                socket: " work ", identityFile: " /tmp/key with spaces.pem ")
        workspace.saveProfile(first)
        first = workspace.selectedProfile!
        precondition(first.name == "Development" && first.destination == "builder")
        precondition(first.arguments == ["--host", "builder", "--socket-name", "work",
                                        "--identity-file", "/tmp/key with spaces.pem"])
        workspace.openTerminal(title: "agent", arguments: ["attach", "$7"])
        let originalTab = workspace.selectedTab!
        let originalPane = originalTab.panes[0]
        precondition(originalPane.command.hasSuffix("attach|$7"), "Preserve literal session IDs.")
        precondition(originalTab.kind == .tmux)
        precondition(originalTab.kind.systemImage != TerminalTabKind.terminal.systemImage,
                     "Tmux and plain terminal tabs have distinct icons.")

        let second = HostProfile(name: "Production", destination: "prod", socketKind: .path, socket: "/tmp/tmux.sock")
        workspace.saveProfile(second)
        workspace.splitTerminal(sideBySide: true)
        precondition(workspace.selectedTab!.panes[1].command.contains("builder|--socket-name|work"),
                     "Split against the tab's host even after switching the sidebar.")
        precondition(workspace.selectedTab!.panes[0].id == originalPane.id, "Keep existing pane identity.")
        workspace.splitTerminal(sideBySide: false)
        workspace.splitTerminal(sideBySide: false)
        workspace.splitTerminal(sideBySide: true)
        precondition(workspace.selectedTab!.panes.count == 4, "Limit splits to four.")
        precondition(!workspace.selectedTab!.sideBySide, "A rejected split must not change orientation.")
        workspace.closeActivePane()
        precondition(workspace.selectedTab!.panes.count == 3)
        precondition(workspace.selectedTab!.panes.contains { $0.id == workspace.selectedTab!.activePane })
        workspace.focusPane(tab: originalTab.id, pane: originalPane.id)
        precondition(workspace.selectedTab!.activePane == originalPane.id)

        workspace.selectHost(second.id)
        workspace.openTerminal()
        let secondTab = workspace.activeTab!
        precondition(workspace.selectedTab!.kind == .terminal)
        workspace.terminalExited(tab: originalTab.id, pane: originalPane.id)
        let source = workspace.tabs.first { $0.id == originalTab.id }!
        workspace.duplicateTab(originalTab.id)
        let copy = workspace.selectedTab!
        precondition(workspace.tabs[1].id == copy.id, "Insert the copy next to the source tab.")
        precondition(copy.profile == first && workspace.selectedHostID == first.id,
                     "Duplicate the right-clicked tab's host, even if another tab is selected.")
        precondition(copy.kind == .tmux && copy.title == source.title)
        precondition(copy.panes.map(\.command) == source.panes.map(\.command),
                     "Reattach the same tmux session and preserve each split's connection command.")
        precondition(copy.sideBySide == source.sideBySide && copy.panes.count == source.panes.count)
        precondition(Set(copy.panes.map(\.id)).isDisjoint(with: source.panes.map(\.id))
                     && copy.id != source.id, "Create independent terminal surfaces.")
        precondition(copy.activePane == copy.panes[0].id && copy.panes.allSatisfy { !$0.processExited },
                     "Start fresh processes and retain the active split position.")
        precondition(workspace.tabs[0].panes[0].id == originalPane.id
                     && workspace.tabs[0].panes[0].processExited,
                     "Duplicating must preserve the source tab and its exit state.")
        workspace.closeTab(copy.id)
        workspace.selectTab(secondTab)
        let countBeforeMissingDuplicate = workspace.tabs.count
        workspace.duplicateTab(UUID())
        precondition(workspace.tabs.count == countBeforeMissingDuplicate && workspace.activeTab == secondTab)
        let tabsBeforeReconnect = workspace.tabs.map(\.id)
        let otherPaneIDs = workspace.selectedTab!.panes.map(\.id)
        workspace.reconnectTab(originalTab.id)
        let reconnected = workspace.selectedTab!
        precondition(workspace.tabs.map(\.id) == tabsBeforeReconnect && reconnected.id == source.id,
                     "Reconnect the right-clicked tab in place without adding or reordering tabs.")
        precondition(reconnected.profile == source.profile && reconnected.kind == .tmux
                     && reconnected.panes.map(\.command) == source.panes.map(\.command)
                     && reconnected.sideBySide == source.sideBySide,
                     "Keep the saved SSH connection, tmux session, shell splits and orientation.")
        precondition(Set(reconnected.panes.map(\.id)).isDisjoint(with: source.panes.map(\.id))
                     && reconnected.panes.allSatisfy { !$0.processExited }
                     && reconnected.activePane == reconnected.panes[0].id,
                     "Replace stalled or exited panes and preserve the focused split position.")
        workspace.terminalExited(tab: source.id, pane: source.panes[0].id)
        precondition(workspace.selectedTab!.panes.allSatisfy { !$0.processExited },
                     "A delayed exit from an old connection must not mark a replacement pane exited.")
        precondition(workspace.tabs.first { $0.id == secondTab }!.panes.map(\.id) == otherPaneIDs,
                     "Reconnecting one tab must not restart another tab's connection.")
        workspace.reconnectTab(UUID())
        precondition(workspace.tabs.map(\.id) == tabsBeforeReconnect && workspace.activeTab == originalTab.id)
        workspace.selectTab(secondTab)
        workspace.cycleTab(-1)
        precondition(workspace.activeTab == originalTab.id)
        precondition(workspace.selectedHostID == first.id, "Selecting a terminal also selects its host context.")
        workspace.cycleTab(-1)
        precondition(workspace.activeTab == secondTab, "Cycle across the first tab.")
        workspace.closeTab(secondTab)
        precondition(workspace.activeTab == originalTab.id)
        precondition(workspace.selectedHostID == first.id, "Revealing another terminal restores its host context.")

        let restored = Workspace(defaults: defaults)
        precondition(restored.profiles == workspace.profiles, "Round-trip hosts and socket settings.")
        precondition(restored.selectedHostID == first.id, "Restore the selected host.")
        workspace.removeProfile(first.id)
        precondition(workspace.selectedTab!.profile == first, "Removing a host must preserve its open tabs.")
        workspace.duplicateTab(originalTab.id)
        precondition(workspace.selectedTab!.profile == first
                     && workspace.selectedTab!.panes.map(\.command) == source.panes.map(\.command),
                     "Duplicate using the original connection snapshot after a host is removed.")
        workspace.closeTab(workspace.activeTab!)
        workspace.reconnectTab(originalTab.id)
        precondition(workspace.selectedTab!.profile == first
                     && workspace.selectedTab!.panes.map(\.command) == source.panes.map(\.command),
                     "Reconnect a removed host using the tab's original connection snapshot.")
        workspace.removeProfile(second.id)
        precondition(workspace.selectedProfile?.destination == "old-devbox", "Select a remaining host.")
        workspace.removeProfile(workspace.selectedHostID!)
        precondition(workspace.selectedHostID == nil)
        precondition(Workspace(defaults: defaults).profiles.isEmpty, "Do not revive a deleted legacy host.")
        while workspace.selectedTab != nil { workspace.closeActivePane() }
        precondition(workspace.tabs.isEmpty && workspace.activeTab == nil)
        workspace.openFiles()
        precondition(workspace.showingFiles && workspace.files == nil && workspace.fileBrowser.choosingHost,
                     "Files is available without a saved host or terminal.")
        workspace.closeActivePane()
        precondition(!workspace.showingFiles, "Command-W closes Files even before choosing a host.")

        let fixture = Data(#"""
        [{"id":"$0","name":"agent","attached_clients":2,"windows":[
          {"id":"@3","index":1,"name":"work","active":true,"panes":[
            {"id":"%4","index":0,"active":true,"command":"claude","cwd":"/home/雪","pid":42}
          ]}
        ]}]
        """#.utf8)
        let sessions = try JSONDecoder().decode([Session].self, from: fixture)
        precondition(sessions[0].attachedClients == 2)
        precondition(sessions[0].windows[0].id == "@3")
        precondition(sessions[0].windows[0].panes[0].cwd == "/home/雪")
        precondition(sessions[0].program == .claude && sessions[0].focusedPane?.id == "%4")
        precondition(SessionProgram(command: "node", windowName: "claude") == .claude,
                     "An assistant hosted by Node can use its tmux window name as an icon hint.")
        precondition(SessionProgram(command: "nodejs", windowName: "Codex") == .codex)
        precondition(SessionProgram(command: "/usr/local/bin/codex", windowName: "claude") == .codex,
                     "A known executable takes priority over a stale window name.")
        precondition(SessionProgram(command: "node", windowName: "game") == .node)
        precondition(SessionProgram(command: "node", windowName: "codexhelper") == .node,
                     "Do not match program names inside unrelated words.")
        precondition(SessionProgram(command: "python3", windowName: "claude") == .other("python3"))
        let mixedSession = Session(id: "$7", name: "mixed", attachedClients: 0, windows: [
            Window(id: "@0", index: 0, name: "claude", active: false, panes: [
                Pane(id: "%0", index: 0, active: true, command: "claude", cwd: "/work/one", pid: 1)
            ]),
            Window(id: "@1", index: 1, name: "codex", active: true, panes: [
                Pane(id: "%1", index: 0, active: false, command: "zsh", cwd: "/work/two", pid: 2),
                Pane(id: "%2", index: 1, active: true, command: "codex", cwd: "/work/two", pid: 3)
            ])
        ])
        precondition(mixedSession.focusedPane?.id == "%2" && mixedSession.program == .codex,
                     "A flat session row previews the active pane in the active window.")
        precondition(mixedSession.paneCount == 3)
        let emptySession = Session(id: "$8", name: "empty", attachedClients: 0, windows: [])
        precondition(emptySession.focusedPane == nil && emptySession.paneCount == 0
                     && emptySession.program.label == "Terminal")
        let fallbackSession = Session(id: "$9", name: "fallback", attachedClients: 0, windows: [
            Window(id: "@2", index: 0, name: "empty", active: true, panes: []),
            Window(id: "@3", index: 1, name: "work", active: false, panes: [
                Pane(id: "%3", index: 0, active: false, command: "zsh", cwd: "/work", pid: 4)
            ])
        ])
        precondition(fallbackSession.focusedPane?.id == "%3",
                     "Keep a preview target available when tmux returns a partial window snapshot.")
        workspace.saveProfile(first)
        let previewPane = sessions[0].windows[0].panes[0]
        workspace.showPreview(previewPane, session: sessions[0])
        precondition(workspace.preview?.session.id == "$0" && workspace.tabs.isEmpty)
        workspace.closeActivePane()
        precondition(workspace.preview == nil, "Command-W closes a standalone preview.")
        workspace.showPreview(previewPane, session: sessions[0])
        workspace.attach(workspace.preview!.session)
        precondition(workspace.preview == nil, "Opening a session dismisses its preview.")
        precondition(workspace.selectedTab!.panes[0].command.hasSuffix("attach|$0"))
        workspace.showPreview(previewPane, session: sessions[0])
        workspace.openTerminal()
        precondition(workspace.preview == nil, "Opening SSH gives the terminal the available space.")
        let preservedTab = workspace.selectedTab!
        workspace.showPreview(previewPane, session: sessions[0])
        workspace.closeActivePane()
        precondition(workspace.preview == nil && workspace.selectedTab!.panes[0].id == preservedTab.panes[0].id,
                     "Closing a preview returns to the existing terminal without closing its pane.")
        workspace.showPreview(previewPane, session: sessions[0])
        workspace.selectTab(preservedTab.id)
        precondition(workspace.preview == nil && workspace.selectedTab!.id == preservedTab.id,
                     "Selecting a terminal tab replaces the preview.")
        workspace.showPreview(previewPane, session: sessions[0])
        workspace.cycleTab(-1)
        precondition(workspace.preview == nil, "Cycling tabs brings the terminal back.")
        precondition(!HostProfile(name: "", destination: "  ").isValid)
        precondition(!HostProfile(name: "", destination: "dev", socketKind: .name).isValid)
        let oldProfile = Data("""
        {"id":"\(UUID().uuidString)","name":"old","destination":"host","socketKind":"Default","socket":""}
        """.utf8)
        let decodedOldProfile = try JSONDecoder().decode(HostProfile.self, from: oldProfile)
        precondition(decodedOldProfile.identityFile == nil)
        precondition(decodedOldProfile.connectionType == .ssh, "Old hosts must continue using SSH.")
        var ssm = HostProfile(name: "SSM node", destination: " i-0123456789abcdef0 ",
                              socketKind: .name, socket: "agents", identityFile: "/ignored/key",
                              connectionType: .ssm, awsRegion: " us-west-2 ", awsProfile: " dev ")
        workspace.saveProfile(ssm)
        ssm = workspace.selectedProfile!
        precondition(ssm.isValid && ssm.shellLabel == "SSM")
        precondition(ssm.arguments == ["--ssm-target", "i-0123456789abcdef0", "--region", "us-west-2",
                                      "--profile", "dev", "--socket-name", "agents"],
                     "SSM uses AWS connection options and never passes an SSH key.")
        precondition(Workspace(defaults: defaults).profiles.contains(ssm), "Persist SSM profile, region and transport.")
        workspace.openTerminal()
        let ssmTab = workspace.selectedTab!
        workspace.saveProfile(first)
        workspace.splitTerminal(sideBySide: true)
        precondition(workspace.selectedTab!.panes[1].command.contains("--ssm-target|i-0123456789abcdef0"),
                     "A split keeps its SSM transport when the sidebar selects SSH.")
        precondition(workspace.selectedTab!.panes[0].id == ssmTab.panes[0].id)
        workspace.openFiles(profile: first)
        workspace.duplicateTab(ssmTab.id)
        precondition(workspace.selectedTab!.profile == ssm && workspace.selectedTab!.kind == .terminal
                     && workspace.selectedTab!.panes.count == 2 && !workspace.showingFiles,
                     "Duplicate an SSM terminal and its splits while dismissing the Files workspace.")
        precondition(workspace.selectedTab!.panes.allSatisfy {
            $0.command.contains("--ssm-target|i-0123456789abcdef0") && $0.command.hasSuffix("shell")
        }, "New SSM shell processes retain their own transport.")
        workspace.closeTab(workspace.activeTab!)
        let ssmBeforeReconnect = workspace.tabs.first { $0.id == ssmTab.id }!
        workspace.openFiles(profile: first)
        workspace.reconnectTab(ssmTab.id)
        let ssmReconnected = workspace.selectedTab!
        precondition(ssmReconnected.id == ssmTab.id && ssmReconnected.profile == ssm
                     && ssmReconnected.kind == .terminal && !workspace.showingFiles
                     && ssmReconnected.panes.map(\.command) == ssmBeforeReconnect.panes.map(\.command)
                     && Set(ssmReconnected.panes.map(\.id)).isDisjoint(with: ssmBeforeReconnect.panes.map(\.id))
                     && ssmReconnected.activePane == ssmReconnected.panes[1].id,
                     "Reconnect SSM shells with the saved transport and focused split, even while Files is open.")
        workspace.saveProfile(ssm)
        let tabsBeforeSftp = workspace.tabs.count
        workspace.openTerminal(arguments: ["sftp"])
        precondition(workspace.tabs.count == tabsBeforeSftp && workspace.files?.profile == ssm,
                     "SSM opens the native file browser without an SFTP terminal.")
        workspace.closeActivePane()
        precondition(workspace.files == nil && workspace.tabs.count == tabsBeforeSftp,
                     "Closing files preserves terminals.")
        workspace.openFiles()
        workspace.saveProfile(first)
        precondition(workspace.files?.profile == ssm, "An open file browser keeps its own connection.")
        workspace.selectTab(ssmTab.id)
        precondition(workspace.files == nil, "Selecting a terminal dismisses the file browser.")
        precondition(!HostProfile(name: "", destination: "ubuntu@host", connectionType: .ssm).isValid)
        precondition(!HostProfile(name: "", destination: "i-xyz", connectionType: .ssm).isValid)
        precondition(HostProfile(name: "", destination: "mi-0123456789abcdef0", connectionType: .ssm).isValid)
        let inheritedAWS = HostProfile(name: "", destination: "i-1234abcd", connectionType: .ssm)
        precondition(inheritedAWS.arguments == ["--ssm-target", "i-1234abcd"],
                     "Empty AWS fields use the normal AWS credential and region configuration.")
        let fileListing = try JSONDecoder().decode(FileListing.self, from: Data(#"""
        {"path":"/home/雪","entries":[
          {"name":"movie ' 1.mp4","size":133780000,"modified":1797404400,"permissions":33188,"kind":"file"},
          {"name":"media","size":4096,"modified":1797404400,"permissions":16877,"kind":"directory"},
          {"name":".config","size":10,"modified":1797404400,"permissions":33152,"kind":"file"}]}
        """#.utf8))
        let filePane = FilePane(profile: ssm, listing: fileListing)
        precondition(filePane.visible.map(\.name) == ["media", "movie ' 1.mp4"])
        precondition(filePane.child("movie ' 1.mp4") == "/home/雪/movie ' 1.mp4", "Preserve literal paths.")
        filePane.filter = "MOVIE"
        filePane.selection = ["movie ' 1.mp4"]
        precondition(filePane.visible.count == 1 && filePane.selected.count == 1)
        filePane.filter = ""; filePane.showHidden = true
        precondition(filePane.visible.count == 3 && filePane.visible[0].isDirectory)
        precondition(FilePane.join("/", "雪") == "/雪")
        let complete = try JSONDecoder().decode(TransferEvent.self, from: Data(#"""
        {"event":"complete","bytes":133780000,"total":133780000,"sha256":"verified"}
        """#.utf8))
        precondition(complete.event == "complete" && complete.bytes == 133780000 && complete.sha256 == "verified")
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<200 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(condition(), "An asynchronous workspace update did not finish.")
        }
        struct Attempt { let profile: HostProfile; let arguments: [String] }
        var attempts: [Attempt] = []
        var released: Set<String> = []
        let localFiles = FilePane(listing: FileListing(path: "/local/Downloads", entries: []),
                                  load: { FileListing(path: $0, entries: []) })
        let files = FilesStore(local: localFiles) { profile, local in
            FileWorkspace(profile: profile, local: local,
                          remote: FilePane(profile: profile, listing: FileListing(path: "/remote", entries: []),
                                           load: { FileListing(path: $0, entries: []) }),
                          transfer: { profile, arguments, _ in
                attempts.append(Attempt(profile: profile, arguments: arguments))
                let path = arguments.last!
                if path == "/remote/b1" && attempts.filter({ $0.arguments.last == path }).count == 1 {
                    throw FileOperationError("Temporary connection failure")
                }
                while !released.contains(path) { try await Task.sleep(for: .milliseconds(10)) }
                return TransferEvent(event: "complete", bytes: 20, total: 20, phase: nil, sha256: "verified")
            })
        }
        files.select(first)
        let filesA = files.current!
        filesA.remote.navigate("/srv/a")
        try await waitUntil { filesA.remote.path == "/srv/a" }
        filesA.enqueue(upload: true, local: "/local/a1", remote: "/srv/a/a1")
        filesA.enqueue(upload: true, local: "/local/a2", remote: "/srv/a/a2")
        try await waitUntil { attempts.count == 1 }
        files.select(ssm)
        let filesB = files.current!
        precondition(filesB.local === filesA.local && filesB.local.path == "/local/Downloads",
                     "Changing remote hosts keeps the local pane and its location.")
        filesB.enqueue(upload: true, local: "/local/b1", remote: "/remote/b1")
        try await waitUntil { filesB.transfers.first?.state == .failed }
        precondition(files.transfers.count == 3 && files.pendingCount == 2,
                     "The global queue includes running, queued and failed tasks from all hosts.")
        files.select(first)
        precondition(files.current === filesA && filesA.remote.path == "/srv/a",
                     "Returning to a host restores its browser and remote location.")
        files.select(ssm)
        released.formUnion(["/srv/a/a1", "/srv/a/a2"])
        try await waitUntil { filesA.transfers.allSatisfy { $0.state == .complete } }
        precondition(attempts.filter { $0.arguments.last?.hasPrefix("/srv/a/") == true }.allSatisfy { $0.profile == first },
                     "Queued transfers retain their original host after switching to SSM.")
        var changedSSM = ssm; changedSSM.awsRegion = "us-east-1"
        files.select(changedSSM)
        precondition(files.current !== filesB && files.current?.profile == changedSSM)
        released.insert("/remote/b1")
        filesB.retry(filesB.transfers[0].id)
        try await waitUntil { filesB.transfers.last?.state == .complete }
        precondition(attempts.last?.profile == ssm, "Retry uses the original profile snapshot, even after that host is edited.")
        let filesC = files.current!
        filesC.enqueue(upload: true, local: "/local/cancel", remote: "/remote/cancel")
        try await waitUntil { filesC.transfers.first?.state == .running }
        var fileHostChecks = 0
        let navigation = Workspace(defaults: defaults, checkConnection: { _ in fileHostChecks += 1 }, fileBrowser: files)
        navigation.openFiles()
        navigation.selectHost(first.id)
        precondition(navigation.showingFiles && navigation.files === filesC && !navigation.canFindSessions,
                     "The sidebar host does not retarget Files or inherit its file connection.")
        navigation.closeActivePane()
        try await Task.sleep(for: .milliseconds(20))
        precondition(!navigation.showingFiles && filesC.transfers.first?.state == .running && fileHostChecks == 0,
                     "Closing Files preserves transfers and Files never starts a terminal host health check.")
        navigation.openFiles()
        precondition(navigation.files === filesC, "Reopening Files preserves the selected remote browser.")
        files.cancelAll()
        try await waitUntil { files.pendingCount == 0 }
        precondition(filesC.transfers.first?.state == .cancelled)
        files.clearFinished()
        precondition(files.transfers.isEmpty)

        var reachable = true
        var tmuxAvailable = true
        var reconnectChecks = 0
        let reconnecting = Workspace(defaults: defaults, terminalCommand: { _, _ in "test" },
                                    checkConnection: { _ in reconnectChecks += 1 },
                                    connectionCheckInterval: .seconds(3600))
        reconnecting.saveProfile(first)
        reconnecting.openTerminal()
        try await waitUntil { reconnectChecks == 1 }
        reconnecting.reconnectTab(reconnecting.activeTab!)
        try await waitUntil { reconnectChecks == 2 }
        precondition(reconnecting.canFindSessions,
                     "Reconnect immediately restarts host health checks after a network change.")
        reconnecting.disconnectHost(first.id)
        let connected = Workspace(defaults: defaults, terminalCommand: { _, _ in "test" },
                                  checkConnection: { _ in
            try await Task.sleep(for: .milliseconds(20))
            if !reachable { throw FileOperationError("Host unreachable") }
        }, loadSessions: { profile in
            try await Task.sleep(for: .milliseconds(20))
            if !tmuxAvailable { throw FileOperationError("tmux is not installed") }
            return [Session(id: "$0", name: profile.displayName, attachedClients: 0, windows: [])]
        }, connectionCheckInterval: .milliseconds(80))
        connected.saveProfile(first)
        precondition(!connected.canFindSessions, "Selecting a host does not mean it is connected.")
        connected.connectHost()
        precondition(!connected.canFindSessions, "Wait for successful authentication before enabling discovery.")
        precondition(connected.connectionState(for: first) == .connecting)
        try await waitUntil { connected.canFindSessions }
        precondition(connected.tabs.isEmpty, "A host can connect and discover tmux without a terminal tab.")
        connected.browse()
        try await waitUntil { connected.hasBrowsed }
        precondition(connected.sessions.first?.name == first.displayName)
        connected.search = "agent"
        connected.saveProfile(ssm)
        precondition(!connected.canFindSessions, "An SSH connection must not enable discovery for an SSM host.")
        precondition(connected.sessions.isEmpty && !connected.hasBrowsed)
        connected.connectHost()
        try await waitUntil { connected.canFindSessions }
        connected.browse()
        try await waitUntil { connected.hasBrowsed }
        precondition(connected.sessions.first?.name == ssm.displayName)
        connected.selectHost(first.id)
        precondition(connected.canFindSessions && connected.sessions.first?.name == first.displayName)
        precondition(connected.search == "agent", "Restore the selected host's session filter and results.")
        connected.browse()
        connected.selectHost(ssm.id)
        try await Task.sleep(for: .milliseconds(40))
        precondition(connected.sessions.first?.name == ssm.displayName,
                     "An in-flight result from another host cannot replace this host's sessions.")
        connected.selectHost(first.id)
        connected.openTerminal()
        let connectedTab = connected.selectedTab!
        connected.terminalExited(tab: connectedTab.id, pane: connectedTab.activePane)
        precondition(connected.canFindSessions && connected.tabs.count == 1,
                     "Closing or exiting a terminal does not disconnect the host workspace.")
        connected.closeActivePane()
        precondition(connected.canFindSessions && connected.tabs.isEmpty)
        connected.openHost(ssm.id)
        precondition(connected.showingHost && connected.sessions.first?.name == ssm.displayName)
        connected.openForwardings()
        precondition(!connected.showingHost && connected.showingForwardings)
        connected.openHost(first.id)
        precondition(connected.showingHost && !connected.showingForwardings && connected.canFindSessions)
        precondition(connected.expandedHostID == first.id)
        connected.toggleHostExpansion(first.id)
        precondition(connected.expandedHostID == nil && connected.selectedHostID == first.id && connected.canFindSessions,
                     "Collapsing the current host preserves selection, connection and sessions.")
        connected.openHost(first.id)
        precondition(connected.expandedHostID == nil, "The single clicks within a double click must not force a host open.")
        connected.toggleHostExpansion(first.id)
        precondition(connected.expandedHostID == first.id)
        connected.toggleHostExpansion(first.id)
        connected.openHost(ssm.id)
        precondition(connected.expandedHostID == ssm.id, "Selecting another host expands its own contents.")
        connected.openHost(first.id)

        precondition(connected.sessionsExpanded)
        connected.toggleSessionsExpansion()
        precondition(!connected.sessionsExpanded && connected.sessions.count == 1 && connected.canFindSessions,
                     "Collapsing the tmux section preserves its connection and sessions.")
        connected.search = ""
        connected.browse()
        try await waitUntil { !connected.browsing }
        precondition(!connected.sessionsExpanded,
                     "Refreshing sessions must not reopen a collapsed tmux section.")
        connected.openHost(ssm.id)
        precondition(connected.sessionsExpanded, "Each host has its own tmux section expansion state.")
        connected.openHost(first.id)
        precondition(!connected.sessionsExpanded && connected.sessions.count == 1,
                     "Switching hosts restores the collapsed section and its session snapshot.")
        connected.toggleSessionsExpansion()
        precondition(connected.sessionsExpanded)

        tmuxAvailable = false
        connected.browse()
        try await waitUntil { connected.error != nil }
        precondition(connected.canFindSessions, "A tmux command failure is not a host authentication failure.")
        tmuxAvailable = true
        connected.browse()
        try await waitUntil { !connected.browsing }
        precondition(connected.error == nil && connected.sessions.count == 1)
        reachable = false
        try await waitUntil { connected.connectionState(for: first) == .failed }
        precondition(!connected.canFindSessions && connected.sessions.isEmpty && !connected.hasBrowsed,
                     "A failed health check disables discovery and clears stale sessions.")
        reachable = true
        connected.connectHost()
        try await waitUntil { connected.canFindSessions }
        connected.disconnectHost(first.id)
        precondition(!connected.canFindSessions && connected.connectionState(for: first) == .disconnected)
        connected.connectHost()
        connected.disconnectHost(first.id)
        try await Task.sleep(for: .milliseconds(50))
        precondition(!connected.canFindSessions, "A cancelled connection check cannot reconnect a host.")
        connected.connectHost()
        try await waitUntil { connected.canFindSessions }
        var edited = first; edited.destination = "another-host"
        connected.saveProfile(edited)
        precondition(!connected.canFindSessions && connected.sessions.isEmpty,
                     "Editing connection settings invalidates the old connection and its tmux snapshot.")
        connected.connectHost()
        try await waitUntil { connected.canFindSessions }
        connected.removeProfile(edited.id)
        precondition(connected.connectedProfiles[edited.id] == nil)
        connected.disconnectHost(ssm.id)

        let forwards = ForwardingStore(defaults: defaults, runner: { _, rule, event in
            event(ForwardEvent(event: "listening", localPort: rule.localPort, active: 0, message: nil))
            try await Task.sleep(for: .seconds(120))
        })
        var rule = ForwardRule(name: " Web ", hostID: ssm.id)
        forwards.save(rule)
        precondition(forwards.rules[0].name == "Web")
        precondition(ForwardingStore(defaults: defaults).rules == forwards.rules, "Restore saved forwardings without starting listeners.")
        precondition(!ForwardingStore(defaults: defaults).hasTasks)
        rule = forwards.rules[0]
        forwards.start(rule, profile: ssm)
        for _ in 0..<100 {
            if forwards.states[rule.id]?.phase == .listening { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(forwards.states[rule.id]?.phase == .listening)
        var conflicting = rule; conflicting.id = UUID()
        forwards.save(conflicting)
        forwards.start(conflicting, profile: ssm)
        precondition(forwards.states[conflicting.id]?.phase == .failed, "Reject duplicate active local ports.")
        forwards.remove(rule.id)
        precondition(forwards.rules.contains { $0.id == rule.id }, "Stop an active rule before deleting it.")
        forwards.stop(rule.id)
        precondition(forwards.states[rule.id]?.phase == .stopping)
        for _ in 0..<100 {
            if !forwards.hasTasks { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!forwards.hasTasks && forwards.states[rule.id]?.phase == .stopped)
        forwards.remove(rule.id)
        precondition(!forwards.rules.contains { $0.id == rule.id })
        rule.remoteHost = "a;id"; precondition(!rule.isValid)
        rule.remoteHost = "::1"; precondition(rule.isValid)
        precondition(rule.destination == "[::1]:8080")
        let event = try JSONDecoder().decode(ForwardEvent.self, from: Data(#"""
        {"event":"connection_error","local_port":8080,"active":0,"message":"Connection refused"}
        """#.utf8))
        precondition(event.message == "Connection refused" && event.localPort == 8080)
        print("Workspace checks passed: host contexts, tmux icons, duplicate/reconnect snapshots and stale exits, connection health checks, splits, files and forwarding lifecycle.")
    }
}
