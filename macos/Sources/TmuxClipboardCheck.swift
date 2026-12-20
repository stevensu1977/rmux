import AppKit

extension TerminalSurface {
    /// Exercise a real tmux copy-mode selection in an isolated server and
    /// pasteboard. No existing tmux server or system clipboard is modified.
    static func checkTmuxCopy(executable: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return false }
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let directory = URL(fileURLWithPath: "/tmp/rmux-tmux-copy-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
        catch { return false }
        let socket = directory.appendingPathComponent("socket").path
        func run(_ arguments: [String]) -> Data? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["-S", socket, "-f", "/dev/null"] + arguments
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "TMUX")
            environment["TERM"] = "xterm-256color"
            environment["LC_ALL"] = "en_US.UTF-8"
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? data : nil
        }
        defer {
            _ = run(["kill-server"])
            try? FileManager.default.removeItem(at: directory)
        }
        let script = "printf '\\033[2J\\033[Halpha beta\\n中文复制🙂\\nlast line\\n'; exec /bin/sleep 60"
        guard run(["new-session", "-d", "-s", "clipboard", "-x", "80", "-y", "24",
                   "/bin/sh", "-c", script]) != nil,
              run(["set-option", "-s", "set-clipboard", "external"]) != nil,
              run(["set-option", "-as", "terminal-features", ",xterm-256color:clipboard"]) != nil else { return false }

        let clipboard = NSPasteboard.withUniqueName()
        clipboard.setString("unchanged", forType: .string)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let command = ["/usr/bin/env", "-u", "TMUX", "TERM=xterm-256color", executable,
                       "-S", socket, "-f", "/dev/null", "attach-session", "-t", "clipboard"]
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
        let terminal = TerminalSurface(command: command, clipboard: clipboard, onClose: {})
        terminal.setVisible(true)
        window.contentView = terminal
        window.orderFront(nil)
        defer {
            terminal.close()
            window.orderOut(nil)
            clipboard.releaseGlobally()
        }
        func waitUntil(_ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if predicate() { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            return false
        }
        guard waitUntil({ terminal.viewportText()?.contains("中文复制🙂") == true }),
              run(["copy-mode", "-t", "clipboard:0.0"]) != nil else { return false }
        for action in ["history-top", "start-of-line", "begin-selection", "cursor-down",
                       "end-of-line", "copy-selection-and-cancel"] {
            guard run(["send-keys", "-t", "clipboard:0.0", "-X", action]) != nil else { return false }
        }
        guard let data = run(["show-buffer"]), let selection = String(data: data, encoding: .utf8),
              selection.contains("alpha beta\n"), selection.contains("中文复制🙂"),
              !selection.contains("last line") else { return false }
        let copied = waitUntil { clipboard.string(forType: .string) == selection }
        if !copied {
            FileHandle.standardError.write(Data("tmux selected text but OSC 52 did not reach the host clipboard.\n".utf8))
        }
        return copied
    }
}
