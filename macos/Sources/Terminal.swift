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
                  let surface = target.target.surface else { return false }
            if action.tag == GHOSTTY_ACTION_SHOW_CHILD_EXITED,
               let userdata = ghostty_surface_userdata(surface) {
                let view = Unmanaged<TerminalSurface>.fromOpaque(userdata).takeUnretainedValue()
                DispatchQueue.main.async { view.onExit() }
                return false
            }
            guard action.tag == GHOSTTY_ACTION_RENDER else { return false }
            ghostty_surface_draw(surface)
            return true
        }
        callbacks.read_clipboard_cb = { _, _, _ in false }
        callbacks.confirm_read_clipboard_cb = { _, _, _, _ in }
        callbacks.write_clipboard_cb = { _, _, _, _, _ in }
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

    init(command: String, onClose: @escaping () -> Void, onFocus: @escaping () -> Void = {},
         onExit: @escaping () -> Void = {}) {
        self.command = command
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
        var selection = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &selection) else { return }
        defer { ghostty_surface_free_text(surface, &selection) }
        let text = String(decoding: UnsafeRawBufferPointer(start: selection.text, count: Int(selection.text_len)), as: UTF8.self)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { sendText(text) }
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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved], owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { moveMouse(event) }
    override func mouseDragged(with event: NSEvent) { moveMouse(event) }
    override func rightMouseDragged(with event: NSEvent) { moveMouse(event) }
    override func mouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT) }
    override func mouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT) }
    override func rightMouseDown(with event: NSEvent) { button(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT) }
    override func rightMouseUp(with event: NSEvent) { button(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT) }

    private func moveMouse(_ event: NSEvent) {
        guard let surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, point.x, point.y, modifiers(event))
    }

    private func button(_ event: NSEvent, _ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e) {
        guard let surface else { return }
        window?.makeFirstResponder(self)
        moveMouse(event)
        _ = ghostty_surface_mouse_button(surface, state, button, modifiers(event))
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
