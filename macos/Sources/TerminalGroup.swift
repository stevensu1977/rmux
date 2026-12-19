import AppKit
import SwiftUI

/// Keep AppKit surfaces in place while inserting, removing, or reorienting splits.
/// Rebuilding SwiftUI branches here would restart their SSH processes.
struct TerminalGroupView: NSViewRepresentable {
    let tab: TerminalTab
    let visible: Bool
    let onFocus: (UUID) -> Void
    let onClose: (UUID) -> Void
    var onExit: (UUID) -> Void = { _ in }

    func makeNSView(context: Context) -> TerminalGroup {
        TerminalGroup()
    }

    func updateNSView(_ view: TerminalGroup, context: Context) {
        view.update(tab: tab, visible: visible, onFocus: onFocus, onClose: onClose, onExit: onExit)
    }

    static func dismantleNSView(_ view: TerminalGroup, coordinator: ()) {
        view.close()
    }
}

final class TerminalGroup: NSSplitView, NSSplitViewDelegate {
    private var panes: [UUID: TerminalPaneContainer] = [:]
    private var activePane: UUID?
    private var visible = false
    private var needsBalance = false
    private var onFocus: (UUID) -> Void = { _ in }
    private var onClose: (UUID) -> Void = { _ in }
    private var onExit: (UUID) -> Void = { _ in }

    init() {
        super.init(frame: .zero)
        isVertical = true
        dividerStyle = .thin
        delegate = self
        setAccessibilityLabel("Terminal splits")
    }

    required init?(coder: NSCoder) { nil }

    override var dividerColor: NSColor { NSColor(white: 0.22, alpha: 1) }

    func update(tab: TerminalTab, visible: Bool, onFocus: @escaping (UUID) -> Void,
                onClose: @escaping (UUID) -> Void, onExit: @escaping (UUID) -> Void = { _ in }) {
        self.onFocus = onFocus
        self.onClose = onClose
        self.onExit = onExit
        let shouldFocus = visible && (!self.visible || activePane != tab.activePane)
        self.visible = visible
        activePane = tab.activePane
        var changed = false
        if isVertical != tab.sideBySide {
            isVertical = tab.sideBySide
            changed = true
        }

        let ids = Set(tab.panes.map(\.id))
        for id in Array(panes.keys) where !ids.contains(id) {
            guard let pane = panes.removeValue(forKey: id) else { continue }
            pane.terminal.close()
            pane.removeFromSuperview()
            changed = true
        }
        for model in tab.panes {
            let pane: TerminalPaneContainer
            if let existing = panes[model.id] {
                pane = existing
            } else {
                pane = TerminalPaneContainer(
                    title: model.title, command: model.command,
                    onFocus: { [weak self] in self?.onFocus(model.id) },
                    onClose: { [weak self] in self?.onClose(model.id) },
                    onExit: { [weak self] in self?.onExit(model.id) }
                )
                panes[model.id] = pane
                addArrangedSubview(pane)
                changed = true
            }
            pane.update(active: model.id == tab.activePane, showHeader: tab.panes.count > 1)
            pane.terminal.setVisible(visible, focus: false)
        }
        if changed {
            needsBalance = true
            needsLayout = true
            adjustSubviews()
        }
        if shouldFocus {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.visible, self.activePane == tab.activePane,
                      let terminal = self.panes[tab.activePane]?.terminal else { return }
                self.window?.makeFirstResponder(terminal)
            }
        }
    }

    func close() {
        for pane in panes.values { pane.terminal.close() }
        panes.removeAll()
    }

    override func layout() {
        super.layout()
        let length = isVertical ? bounds.width : bounds.height
        guard needsBalance, length > 1, arrangedSubviews.count > 1 else { return }
        needsBalance = false
        let count = arrangedSubviews.count
        let size = (length - CGFloat(count - 1) * dividerThickness) / CGFloat(count)
        for index in 0..<(count - 1) {
            setPosition(CGFloat(index + 1) * size + CGFloat(index) * dividerThickness, ofDividerAt: index)
        }
    }

    static func checkRenderer(command: String) -> Bool {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return false
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let group = TerminalGroup()
        window.contentView = group
        window.orderFront(nil)
        defer { group.close(); window.orderOut(nil) }
        var tab = TerminalTab(profile: HostProfile(name: "check", destination: "localhost"),
                              title: "check", command: command)
        var exited: Set<UUID> = []
        func update() {
            group.update(tab: tab, visible: true, onFocus: { _ in }, onClose: { _ in },
                         onExit: { exited.insert($0) })
            group.layoutSubtreeIfNeeded()
        }
        func waitForOutput() -> Bool {
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if group.panes.values.allSatisfy({
                    $0.terminal.bounds.width > 50 && $0.terminal.bounds.height > 50
                        && $0.terminal.viewportText()?.contains("rmux \(version)") == true
                }) { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
            return false
        }
        update()
        guard waitForOutput(), let original = group.panes[tab.activePane]?.terminal else { return false }
        let firstID = tab.activePane
        let exitDeadline = Date().addingTimeInterval(3)
        while !exited.contains(firstID), Date() < exitDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        guard exited.contains(firstID) else { return false }
        let split = TerminalPane(title: "split", command: command)
        tab.panes.append(split)
        tab.activePane = split.id
        update()
        guard waitForOutput(), group.panes[firstID]?.terminal === original else { return false }
        tab.sideBySide = false
        update()
        guard waitForOutput(), group.panes[firstID]?.terminal === original else { return false }
        tab.panes.removeLast()
        tab.activePane = firstID
        update()
        guard group.panes.count == 1, group.panes[firstID]?.terminal === original, waitForOutput() else { return false }
        group.update(tab: tab, visible: false, onFocus: { _ in }, onClose: { _ in })
        guard window.firstResponder !== original, group.panes[firstID]?.terminal === original else { return false }
        update()
        guard waitForOutput(), group.panes[firstID]?.terminal === original else { return false }
        tab.restartPanes()
        update()
        guard group.panes[firstID] == nil, original.viewportText() == nil,
              let replacement = group.panes[tab.activePane]?.terminal,
              replacement !== original, waitForOutput() else { return false }
        return group.panes.count == 1 && window.firstResponder === replacement
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        proposedMinimumPosition + min(140, (isVertical ? bounds.width : bounds.height) / CGFloat(max(panes.count, 1)) / 2)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        proposedMaximumPosition - min(140, (isVertical ? bounds.width : bounds.height) / CGFloat(max(panes.count, 1)) / 2)
    }
}

private final class TerminalPaneContainer: NSView {
    let terminal: TerminalSurface
    private let header = NSView()
    private let titleLabel: NSTextField
    private let closeButton = NSButton()
    private var headerHeight: NSLayoutConstraint!
    private let onClose: () -> Void

    init(title: String, command: String, onFocus: @escaping () -> Void, onClose: @escaping () -> Void,
         onExit: @escaping () -> Void) {
        terminal = TerminalSurface(command: command, onClose: onClose, onFocus: onFocus, onExit: onExit)
        titleLabel = NSTextField(labelWithString: title)
        self.onClose = onClose
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 16 / 255, green: 19 / 255, blue: 24 / 255, alpha: 1).cgColor
        titleLabel.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close terminal pane")
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(closePane)
        closeButton.toolTip = "Close terminal pane (⌘W)"
        header.wantsLayer = true
        for view in [header, terminal] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [titleLabel, closeButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        headerHeight = header.heightAnchor.constraint(equalToConstant: 28)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerHeight,
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8),
            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),
            terminal.topAnchor.constraint(equalTo: header.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(active: Bool, showHeader: Bool) {
        headerHeight.constant = showHeader ? 28 : 0
        header.isHidden = !showHeader
        titleLabel.textColor = active ? NSColor(red: 0.52, green: 0.85, blue: 0.72, alpha: 1) : .secondaryLabelColor
        header.layer?.backgroundColor = NSColor(white: active ? 0.14 : 0.10, alpha: 1).cgColor
    }

    @objc private func closePane() { onClose() }
}
