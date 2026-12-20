import AppKit
import GhosttyKit

final class GhosttyRuntime {
    static let shared = GhosttyRuntime()
    private(set) var app: ghostty_app_t?

    private init() {
        guard let resources = Bundle.main.resourceURL else { return }
        setenv("GHOSTTY_RESOURCES_DIR", resources.appendingPathComponent("ghostty").path, 1)
        guard ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == 0,
              let config = ghostty_config_new() else { return }
        defer { ghostty_config_free(config) }
        ghostty_config_load_file(config, resources.appendingPathComponent("terminal.conf").path)
        ghostty_config_finalize(config)

        var callbacks = ghostty_runtime_config_s()
        callbacks.userdata = Unmanaged.passUnretained(self).toOpaque()
        callbacks.wakeup_cb = { userdata in
            guard let userdata else { return }
            let runtime = Unmanaged<GhosttyRuntime>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async {
                if let app = runtime.app { ghostty_app_tick(app) }
            }
        }
        callbacks.action_cb = { _, target, action in
            guard target.tag == GHOSTTY_TARGET_SURFACE,
                  let surface = target.target.surface,
                  let userdata = ghostty_surface_userdata(surface) else { return false }
            let view = Unmanaged<TerminalSurface>.fromOpaque(userdata).takeUnretainedValue()
            switch action.tag {
            case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
                DispatchQueue.main.async { view.onExit() }
                return false
            case GHOSTTY_ACTION_OPEN_URL:
                let value = action.action.open_url
                if let pointer = value.url {
                    // Ghostty owns this buffer only for the duration of the callback.
                    let text = String(decoding: UnsafeRawBufferPointer(start: pointer, count: Int(value.len)), as: UTF8.self)
                    view.openWebLink(text)
                }
                // Handled even for unsupported schemes: don't invoke Ghostty's fallback opener.
                return true
            case GHOSTTY_ACTION_MOUSE_OVER_LINK:
                let value = action.action.mouse_over_link
                let text = value.url.map {
                    String(decoding: UnsafeRawBufferPointer(start: $0, count: Int(value.len)), as: UTF8.self)
                }
                view.setHoveredLink(text)
                return true
            case GHOSTTY_ACTION_RENDER:
                ghostty_surface_draw(surface)
                return true
            default:
                return false
            }
        }
        callbacks.read_clipboard_cb = { _, _, _ in false }
        callbacks.confirm_read_clipboard_cb = { _, _, _, _ in }
        callbacks.write_clipboard_cb = { userdata, clipboard, contents, count, confirm in
            guard let userdata, clipboard == GHOSTTY_CLIPBOARD_STANDARD,
                  !confirm, let contents else { return }
            let view = Unmanaged<TerminalSurface>.fromOpaque(userdata).takeUnretainedValue()
            for item in UnsafeBufferPointer(start: contents, count: Int(count)) {
                guard let mime = item.mime, String(cString: mime) == "text/plain",
                      let data = item.data else { continue }
                view.writeClipboard(String(cString: data))
                return
            }
        }
        callbacks.close_surface_cb = { userdata, _ in
            guard let userdata else { return }
            let view = Unmanaged<TerminalSurface>.fromOpaque(userdata).takeUnretainedValue()
            DispatchQueue.main.async { view.onClose() }
        }
        app = ghostty_app_new(&callbacks, config)
    }
}

final class TerminalSurface: NSView, NSTextInputClient {
    let onClose: () -> Void
    let onExit: () -> Void
    private let onFocus: () -> Void
    private let command: String
    private var surface: ghostty_surface_t?
    private var visible = false
    private var sizeInPixels = CGSize.zero
    private var contentScale: CGFloat = 0
    private var displayID: UInt32?
    private var marked = ""
    private var markedSelection = NSRange(location: NSNotFound, length: 0)
    private var interpretedText: String?
    private var interpreting = false
    private var didCommand = false
    private let clipboard: NSPasteboard
    private let openURL: (URL) -> Void
    private var hoveredLink: String?
    private var mouseLocation: NSPoint?
    private var mouseModifierBits: UInt32?

    init(command: String, clipboard: NSPasteboard = .general,
         openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         onClose: @escaping () -> Void, onFocus: @escaping () -> Void = {},
         onExit: @escaping () -> Void = {}) {
        self.command = command
        self.clipboard = clipboard
        self.openURL = openURL
        self.onClose = onClose
        self.onFocus = onFocus
        self.onExit = onExit
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { return nil }

    override var acceptsFirstResponder: Bool { surface != nil }
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        if surface == nil { start(scale: window.backingScaleFactor) }
        resize()
        if visible { window.makeFirstResponder(self) }
    }

    override func layout() {
        super.layout()
        resize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resize()
    }

    override func becomeFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, true) }
        DispatchQueue.main.async { [weak self] in self?.onFocus() }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        if let surface { ghostty_surface_set_focus(surface, false) }
        return super.resignFirstResponder()
    }

    func setVisible(_ visible: Bool, focus: Bool = true) {
        guard self.visible != visible else { return }
        self.visible = visible
        if let surface { ghostty_surface_set_occlusion(surface, visible) }
        if !visible, window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        }
        if visible && focus {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.visible else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }

    func close() {
        if let surface {
            self.surface = nil
            ghostty_surface_free(surface)
        }
    }

    private func start(scale: CGFloat) {
        if let app = GhosttyRuntime.shared.app {
            let userdata = Unmanaged.passUnretained(self).toOpaque()
            var config = ghostty_surface_config_new()
            config.platform_tag = GHOSTTY_PLATFORM_MACOS
            config.platform.macos = ghostty_platform_macos_s(nsview: userdata)
            config.userdata = userdata
            config.scale_factor = scale
            surface = command.withCString { command in
                config.command = command
                return ghostty_surface_new(app, &config)
            }
        }
        if let surface {
            ghostty_surface_set_occlusion(surface, visible)
        } else {
            let message = NSTextField(labelWithString: "The Ghostty terminal could not start.")
            message.translatesAutoresizingMaskIntoConstraints = false
            addSubview(message)
            NSLayoutConstraint.activate([
                message.centerXAnchor.constraint(equalTo: centerXAnchor),
                message.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }

    private func resize() {
        guard let surface, let window, bounds.width >= 1, bounds.height >= 1 else { return }
        let size = convertToBacking(bounds).size
        let scale = window.backingScaleFactor
        if scale != contentScale {
            contentScale = scale
            ghostty_surface_set_content_scale(surface, scale, scale)
        }
        if size != sizeInPixels {
            sizeInPixels = size
            ghostty_surface_set_size(surface, UInt32(size.width), UInt32(size.height))
        }
        if let display = window.screen?.deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? NSNumber,
           display.uint32Value != displayID {
            displayID = display.uint32Value
            ghostty_surface_set_display_id(surface, display.uint32Value)
        }
    }

    override func keyDown(with event: NSEvent) {
        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        if !hasMarkedText(), !event.modifierFlags.intersection([.control, .command]).isEmpty {
            sendKey(event, action: action)
            return
        }
        let wasMarked = hasMarkedText()
        interpreting = true
        interpretedText = nil
        didCommand = false
        interpretKeyEvents([event])
        interpreting = false
        if let text = interpretedText {
            if wasMarked { sendText(text) }
            else { sendKey(event, action: action, text: text) }
        } else if didCommand || (!wasMarked && !hasMarkedText() && !event.modifierFlags.contains(.option)) {
            sendKey(event, action: action)
        }
    }

    override func keyUp(with event: NSEvent) {
        sendKey(event, action: GHOSTTY_ACTION_RELEASE)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": copy(nil)
        case "v": paste(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    @objc func copy(_ sender: Any?) {
        guard let surface else { return }
        let action = "copy_to_clipboard"
        action.withCString { _ = ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
    }

    private func selectedText() -> String? {
        guard let surface else { return nil }
        var selection = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &selection) else { return nil }
        defer { ghostty_surface_free_text(surface, &selection) }
        guard selection.text_len > 0 else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: selection.text, count: Int(selection.text_len)), as: UTF8.self)
    }

    fileprivate func writeClipboard(_ text: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.writeClipboard(text) }
            return
        }
        clipboard.clearContents()
        clipboard.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        if let text = clipboard.string(forType: .string) { sendText(text) }
    }

    private func sendKey(_ event: NSEvent, action: ghostty_input_action_e, text: String? = nil) {
        guard let surface else { return }
        var key = ghostty_input_key_s()
        key.action = action
        key.mods = modifiers(event)
        key.keycode = UInt32(event.keyCode)
        key.unshifted_codepoint = event.charactersIgnoringModifiers?.lowercased().unicodeScalars.first?.value ?? 0
        key.composing = hasMarkedText()
        if let text, let first = text.utf8.first, first >= 0x20 {
            key.consumed_mods = ghostty_input_mods_e(key.mods.rawValue & (GHOSTTY_MODS_SHIFT.rawValue | GHOSTTY_MODS_ALT.rawValue))
            text.withCString { pointer in
                key.text = pointer
                _ = ghostty_surface_key(surface, key)
            }
        } else {
            _ = ghostty_surface_key(surface, key)
        }
    }

    private func sendText(_ text: String) {
        guard let surface, !text.isEmpty else { return }
        text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
    }

    private func modifiers(_ event: NSEvent) -> ghostty_input_mods_e {
        let flags = event.modifierFlags
        let pairs: [(NSEvent.ModifierFlags, ghostty_input_mods_e)] = [
            (.shift, GHOSTTY_MODS_SHIFT), (.control, GHOSTTY_MODS_CTRL),
            (.option, GHOSTTY_MODS_ALT), (.command, GHOSTTY_MODS_SUPER), (.capsLock, GHOSTTY_MODS_CAPS),
        ]
        return ghostty_input_mods_e(pairs.reduce(0) { $0 | (flags.contains($1.0) ? $1.1.rawValue : 0) })
    }

    private func mouseModifiers(_ event: NSEvent) -> ghostty_input_mods_e {
        var mods = modifiers(event)
        if event.modifierFlags.contains(.command), let surface, ghostty_surface_mouse_captured(surface) {
            // Ghostty uses Shift to release application mouse capture, then strips
            // that modifier for link matching. Reserve Command-click locally in TUIs.
            mods = ghostty_input_mods_e(mods.rawValue | GHOSTTY_MODS_SHIFT.rawValue)
        }
        return mods
    }

    fileprivate func openWebLink(_ text: String) {
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in self?.openURL(url) }
    }

    fileprivate func setHoveredLink(_ text: String?) {
        let link = text.flatMap { $0.isEmpty ? nil : $0 }
        guard hoveredLink != link else { return }
        hoveredLink = link
        toolTip = link
        window?.invalidateCursorRects(for: self)
        if mouseLocation != nil { (link == nil ? NSCursor.iBeam : .pointingHand).set() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: hoveredLink == nil ? .iBeam : .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { moveMouse(event) }
    override func mouseExited(with event: NSEvent) {
        mouseLocation = nil
        mouseModifierBits = nil
        if let surface { ghostty_surface_mouse_pos(surface, -1, -1, mouseModifiers(event)) }
        setHoveredLink(nil)
    }
    override func flagsChanged(with event: NSEvent) {
        guard let point = mouseLocation else { return }
        updateMouse(at: point, event: event)
    }
    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }
    override func rightMouseDragged(with event: NSEvent) { moveMouse(event) }
    override func mouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT) }
    override func mouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT) }
    override func rightMouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT) }
    override func rightMouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT) }

    private func moveMouse(_ event: NSEvent) {
        updateMouse(at: convert(event.locationInWindow, from: nil), event: event)
    }

    private func updateMouse(at point: NSPoint, event: NSEvent) {
        guard let surface else { return }
        let mods = mouseModifiers(event)
        if mouseModifierBits != mods.rawValue {
            // Invalidate Ghostty's same-cell link cache when only modifiers change.
            ghostty_surface_mouse_pos(surface, -1, -1, mods)
            mouseModifierBits = mods.rawValue
        }
        mouseLocation = point
        ghostty_surface_mouse_pos(surface, point.x, point.y, mods)
    }

    private func button(_ event: NSEvent, _ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e) {
        guard let surface else { return }
        window?.makeFirstResponder(self)
        moveMouse(event)
        _ = ghostty_surface_mouse_button(surface, state, button, mouseModifiers(event))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, event.hasPreciseScrollingDeltas ? 1 : 0)
    }

    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: marked.utf16.count) : NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { markedSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        markedSelection = selectedRange
        if let surface {
            marked.withCString { ghostty_surface_preedit(surface, $0, UInt(marked.utf8.count)) }
        }
    }

    func unmarkText() {
        setMarkedText("", selectedRange: NSRange(location: NSNotFound, length: 0), replacementRange: NSRange())
    }

    func insertText(_ value: Any, replacementRange: NSRange) {
        let text = (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        unmarkText()
        if interpreting { interpretedText = (interpretedText ?? "") + text }
        else { sendText(text) }
    }

    override func doCommand(by selector: Selector) { didCommand = true }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else { return .zero }
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        actualRange?.pointee = range
        return window.convertToScreen(convert(NSRect(x: x, y: y, width: width, height: height), to: nil))
    }

    func viewportText() -> String? {
        guard let surface else { return nil }
        let viewport = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, viewport, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(decoding: UnsafeRawBufferPointer(start: text.text, count: Int(text.text_len)), as: UTF8.self)
    }

    static func checkSelectionCopy() -> Bool {
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let clipboard = NSPasteboard.withUniqueName()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let terminal = TerminalSurface(
            command: "/bin/sh -c 'printf \"\\033[2J\\033[3J\\033[Halpha beta\\n中文复制🙂\\nlast line\\n\"; stty raw -echo; exec /bin/cat'",
            clipboard: clipboard, onClose: {})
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
        func require(_ condition: Bool, _ message: String) -> Bool {
            if !condition {
                FileHandle.standardError.write(Data("Selection copy check failed: \(message)\n".utf8))
            }
            return condition
        }
        guard waitUntil({ terminal.viewportText()?.contains("中文复制🙂") == true }),
              let surface = terminal.surface else {
            return require(false, "local fixture output")
        }
        let size = ghostty_surface_size(surface)
        let scale = window.backingScaleFactor
        let wordPoint = NSPoint(x: 12 + Double(size.cell_width_px) / scale * 1.5,
                                y: 10 + Double(size.cell_height_px) / scale * 0.5)
        func event(_ type: NSEvent.EventType, clicks: Int, point: NSPoint? = nil,
                   flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: terminal.convert(point ?? wordPoint, to: nil),
                               modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil,
                               eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        func click(_ count: Int, flags: NSEvent.ModifierFlags = []) {
            terminal.mouseDown(with: event(.leftMouseDown, clicks: count, flags: flags))
            terminal.mouseUp(with: event(.leftMouseUp, clicks: count, flags: flags))
        }
        func pauseClicks() {
            let deadline = Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.05)
            while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        }
        func action(_ value: String) -> Bool {
            value.withCString { ghostty_surface_binding_action(surface, $0, UInt(value.utf8.count)) }
        }
        func selectAll() -> String? {
            guard action("select_all") else { return nil }
            return terminal.selectedText()
        }
        func resetClipboard() { clipboard.clearContents(); clipboard.setString("unchanged", forType: .string) }
        func contents() -> String? { clipboard.string(forType: .string) }

        guard let original = selectAll(),
              require(contents()?.contains("中文复制🙂") == true && contents()?.contains("alpha beta\n") == true,
                      "native Unicode multiline selection copies through the runtime callback") else { return false }
        resetClipboard()
        terminal.copy(nil)
        guard require(contents()?.trimmingCharacters(in: .whitespacesAndNewlines)
                        == original.trimmingCharacters(in: .whitespacesAndNewlines),
                      "explicit copy uses Ghostty's native copy action") else { return false }

        // A standalone click clears the selection without replacing the clipboard.
        pauseClicks()
        resetClipboard()
        click(1)
        guard require(contents() == "unchanged", "a single click must not copy") else { return false }
        click(2)
        guard require(terminal.selectedText() == "alpha" && contents() == "alpha",
                      "native double-click selects and copies a word (selected: \(terminal.selectedText() ?? "<none>"))") else { return false }
        resetClipboard()
        click(3)
        guard require(contents()?.contains("alpha beta") == true && terminal.selectedText()?.contains("alpha beta") == true,
                      "native triple-click selects and copies a line") else { return false }

        pauseClicks()
        resetClipboard()
        let endPoint = NSPoint(x: 120, y: wordPoint.y + Double(size.cell_height_px) / scale)
        terminal.mouseDown(with: event(.leftMouseDown, clicks: 1))
        terminal.mouseDragged(with: event(.leftMouseDragged, clicks: 1, point: endPoint))
        guard require(contents() == "unchanged", "dragging must not copy until mouse release") else { return false }
        terminal.mouseUp(with: event(.leftMouseUp, clicks: 1, point: endPoint))
        guard require(contents()?.contains("\n") == true && contents()?.contains("中文") == true,
                      "releasing a drag copies a multiline Unicode range") else { return false }

        guard action("csi:?1000h") else { return false }
        guard waitUntil({ ghostty_surface_mouse_captured(surface) }) else {
            return require(false, "enable application mouse reporting")
        }
        resetClipboard()
        click(1)
        click(2)
        guard require(contents() == "unchanged", "application mouse reporting must not copy") else { return false }

        pauseClicks()
        click(1, flags: .shift)
        click(2, flags: .shift)
        guard require(contents() == "alpha", "Shift bypasses application mouse reporting for local selection") else { return false }
        guard action("csi:?1000l") else { return false }
        guard waitUntil({ !ghostty_surface_mouse_captured(surface) }) else { return false }

        // tmux uses OSC 52 to copy its own selection to the terminal's
        // clipboard, independently of Ghostty's local text selection.
        resetClipboard()
        let tmuxCopy = "tmux copy\n中文复制🙂"
        let encoded = Data(tmuxCopy.utf8).base64EncodedString()
        guard action("text:\\x1b]52;c;\(encoded)\\x07clipboard-check-done") else { return false }
        guard waitUntil({ terminal.viewportText()?.contains("clipboard-check-done") == true }),
              require(waitUntil { contents() == tmuxCopy },
                      "OSC 52 writes copy Unicode multiline text to the host clipboard") else { return false }
        pauseClicks()
        click(1)
        resetClipboard()
        terminal.copy(nil)
        return require(contents() == "unchanged", "copy without a selection preserves clipboard contents")
    }

    static func checkLinkOpen() -> Bool {
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let plain = "https://example.test/plain"
        let markdown = "https://example.test/screenshots/preview.jpg?size=large#image"
        let local = "http://localhost:8765/view?q=demo#part"
        let wrapped = "https://example.test/" + String(repeating: "segment/", count: 24) + "image.png?width=1024&mode=fit#preview"
        let osc8 = "https://example.test/hidden-destination"
        let fixture = "\u{1b}[2J\u{1b}[3J\u{1b}[H\(plain)\n[preview](\(markdown))\n\(local)\n\(wrapped)\n\u{1b}]8;;\(osc8)\u{7}Open screenshot\u{1b}]8;;\u{7}\n\u{1b}]8;;file:///tmp/rmux-link-check\u{7}Unsupported link\u{1b}]8;;\u{7}\nlink-check-ready\n"
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("rmux-link-check-\(UUID().uuidString).sh")
        let shell = "printf '%s' '\(fixture)'\nstty raw -echo\nexec /bin/cat\n"
        do { try shell.write(to: script, atomically: true, encoding: .utf8) }
        catch { return false }
        defer { try? FileManager.default.removeItem(at: script) }
        let clipboard = NSPasteboard.withUniqueName()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        var opened: [URL] = []
        let terminal = TerminalSurface(command: "/bin/sh '\(script.path)'", clipboard: clipboard,
                                       openURL: { opened.append($0) }, onClose: {})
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
        func require(_ condition: Bool, _ message: String) -> Bool {
            if !condition { FileHandle.standardError.write(Data("Link check failed: \(message)\n".utf8)) }
            return condition
        }
        guard waitUntil({ terminal.viewportText()?.contains("link-check-ready") == true }),
              let surface = terminal.surface else { return require(false, "fixture output") }
        let size = ghostty_surface_size(surface)
        let scale = window.backingScaleFactor
        func point(_ column: Int, _ row: Int) -> NSPoint {
            NSPoint(x: 12 + (Double(column) + 0.5) * Double(size.cell_width_px) / scale,
                    y: 10 + (Double(row) + 0.5) * Double(size.cell_height_px) / scale)
        }
        func event(_ type: NSEvent.EventType, _ point: NSPoint, _ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: terminal.convert(point, to: nil), modifierFlags: flags,
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        func flagsChanged(_ flags: NSEvent.ModifierFlags) {
            let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, characters: "", charactersIgnoringModifiers: "",
                                        isARepeat: false, keyCode: 0x37)!
            terminal.flagsChanged(with: event)
        }
        func click(_ point: NSPoint, flags: NSEvent.ModifierFlags = .command) {
            terminal.mouseMoved(with: event(.mouseMoved, point, flags))
            terminal.mouseDown(with: event(.leftMouseDown, point, flags))
            terminal.mouseUp(with: event(.leftMouseUp, point, flags))
        }
        func expectOpen(_ url: String, at point: NSPoint) -> Bool {
            let before = opened.count
            click(point)
            guard require(waitUntil { opened.count == before + 1 }, "Command-click opens \(url)") else { return false }
            return require(opened.last?.absoluteString == url, "complete URL, without Markdown delimiters or line breaks")
        }
        func drainCallbacks() { RunLoop.current.run(until: Date().addingTimeInterval(0.08)) }
        func action(_ value: String) -> Bool {
            value.withCString { ghostty_surface_binding_action(surface, $0, UInt(value.utf8.count)) }
        }
        let plainPoint = point(12, 0)
        click(plainPoint, flags: [])
        drainCallbacks()
        guard require(opened.isEmpty, "ordinary clicks do not open a browser") else { return false }
        terminal.mouseMoved(with: event(.mouseMoved, plainPoint, []))
        flagsChanged(.command)
        guard require(terminal.hoveredLink == plain && terminal.toolTip == plain, "Command hover without moving the pointer") else { return false }
        flagsChanged([])
        guard require(terminal.hoveredLink == nil && terminal.toolTip == nil, "releasing Command clears link hover") else { return false }
        guard expectOpen(plain, at: plainPoint),
              expectOpen(markdown, at: point(22, 1)),
              expectOpen(local, at: point(12, 2)),
              expectOpen(wrapped, at: point(12, 3)),
              expectOpen(wrapped, at: point(5, 4)) else { return false }
        let oscRow = 3 + (wrapped.utf8.count + Int(size.columns) - 1) / Int(size.columns)
        guard expectOpen(osc8, at: point(5, oscRow)) else { return false }
        let before = opened.count
        click(point(5, oscRow + 1))
        drainCallbacks()
        guard require(opened.count == before, "unsupported OSC 8 schemes are handled without a fallback launch") else { return false }
        terminal.mouseMoved(with: event(.mouseMoved, plainPoint, .command))
        terminal.mouseDown(with: event(.leftMouseDown, plainPoint, .command))
        let dragPoint = point(22, 0)
        terminal.mouseDragged(with: event(.leftMouseDragged, dragPoint, .command))
        terminal.mouseUp(with: event(.leftMouseUp, dragPoint, .command))
        drainCallbacks()
        guard require(opened.count == before, "dragging over a link does not open it") else { return false }

        guard action("csi:?1000h"), waitUntil({ ghostty_surface_mouse_captured(surface) }) else {
            return require(false, "application mouse reporting enabled")
        }
        // Simulate a TUI that also asks to capture Shift; local gestures stay available.
        guard action("csi:>1s") else { return false }
        terminal.mouseMoved(with: event(.mouseMoved, plainPoint, []))
        flagsChanged(.command)
        guard require(terminal.hoveredLink == plain, "Command hover bypasses application capture") else { return false }
        guard expectOpen(plain, at: plainPoint), expectOpen(osc8, at: point(5, oscRow)) else { return false }
        let after = opened.count
        click(plainPoint, flags: [])
        drainCallbacks()
        guard require(opened.count == after, "ordinary captured clicks do not open links") else { return false }
        let exitEvent = NSEvent.enterExitEvent(with: .mouseExited, location: terminal.convert(plainPoint, to: nil),
                                              modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                              trackingNumber: 0, userData: nil)!
        terminal.mouseExited(with: exitEvent)
        return require(terminal.hoveredLink == nil && terminal.toolTip == nil, "leaving the terminal clears link hover")
    }

    static func checkRenderer(command: String) -> Bool {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return false
        }
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let terminal = TerminalSurface(command: command, onClose: {})
        terminal.setVisible(true)
        window.contentView = terminal
        window.orderFront(nil)
        defer {
            terminal.close()
            window.orderOut(nil)
        }
        guard terminal.surface != nil else {
            FileHandle.standardError.write(Data("Could not create a Ghostty surface.\n".utf8))
            return false
        }
        let deadline = Date().addingTimeInterval(8)
        var output = ""
        while Date() < deadline {
            if let content = terminal.viewportText() {
                output = content
                if output.contains("rmux \(version)") { return true }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        FileHandle.standardError.write(Data("Terminal output: \(output.suffix(2000))\n".utf8))
        return false
    }
}
