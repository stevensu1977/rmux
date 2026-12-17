import AppKit
import SwiftUI

@MainActor
struct ForwardingView: View {
    @ObservedObject var store: ForwardingStore
    let profiles: [HostProfile]
    let selectedHost: UUID?
    let onClose: () -> Void
    @State private var editing: ForwardRule?
    @State private var filter = ""

    private var filtered: [ForwardRule] {
        store.rules.filter { rule in
            filter.isEmpty || [rule.title, rule.endpoint, rule.destination, host(rule)?.displayName ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(filter) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.left.arrow.right").foregroundStyle(Workbench.accent)
                Text("Port Forwarding").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(action: newRule) { Label("New Forwarding", systemImage: "plus") }
                    .disabled(profiles.isEmpty).help("Create a local TCP forwarding")
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Close port forwarding (⌘W)")
            }.padding(.horizontal, 20).frame(height: 52).background(Workbench.sidebar)
            Divider().overlay(Workbench.line)
            HStack(spacing: 8) {
                Image(systemName: "lock.shield").foregroundStyle(Workbench.accent)
                Text("Remote services, available on this Mac.").font(.system(size: 12))
                Spacer()
                Text("127.0.0.1 only").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }.padding(.horizontal, 24).padding(.top, 24)
            if store.rules.isEmpty {
                VStack(spacing: 18) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.system(size: 36, weight: .light)).foregroundStyle(Workbench.accent)
                    Text("Bring a remote port home.").font(.system(size: 23, weight: .medium))
                    Text("Reach a remote web app, database, or development server\nthrough an SSH or AWS SSM connection.")
                        .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineSpacing(5)
                    Button(action: newRule) { Label("New Forwarding", systemImage: "plus") }
                        .buttonStyle(.borderedProminent).disabled(profiles.isEmpty)
                    if profiles.isEmpty { Text("Add a host to create your first forwarding.").font(.caption).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter forwardings", text: $filter).textFieldStyle(.plain)
                    Spacer()
                    Text("\(store.rules.count) saved").font(.system(size: 11)).foregroundStyle(.secondary)
                }.padding(12).background(Workbench.raised, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 24).padding(.top, 18)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 16)], spacing: 16) {
                        ForEach(filtered) { rule in card(rule) }
                    }.padding(24)
                    if filtered.isEmpty { Text("No matching forwardings").foregroundStyle(.secondary).padding() }
                }
            }
            HStack {
                Text("Rules are saved locally. Start each forwarding when you need it.")
                Spacer()
                Text("TCP · SSH / SSM").font(.system(size: 10, design: .monospaced))
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(16)
                .background(Workbench.sidebar)
        }.background(Workbench.background)
            .sheet(item: $editing) { rule in
                ForwardingEditor(rule: rule, profiles: profiles) { store.save($0) }
            }
    }

    private func host(_ rule: ForwardRule) -> HostProfile? { profiles.first { $0.id == rule.hostID } }
    private func newRule() {
        guard let id = selectedHost ?? profiles.first?.id else { return }
        editing = ForwardRule(hostID: id)
    }

    private func card(_ rule: ForwardRule) -> some View {
        let state = store.states[rule.id] ?? ForwardState()
        let profile = host(rule)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 11) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(Workbench.accent)
                    .frame(width: 42, height: 42)
                    .background(Workbench.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 5) {
                    Text(rule.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(profile?.displayName ?? "Host removed").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(profile?.shellLabel ?? "—").font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary).padding(5).background(Workbench.background, in: RoundedRectangle(cornerRadius: 4))
                Menu {
                    Button("Edit…") { editing = rule }.disabled(state.running)
                    Button("Copy local address") {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(rule.endpoint, forType: .string)
                    }
                    Button("Open in browser") { NSWorkspace.shared.open(URL(string: "http://\(rule.endpoint)")!) }
                        .disabled(state.phase != .listening)
                    Divider()
                    Button("Delete", role: .destructive) { store.remove(rule.id) }.disabled(state.running)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).fixedSize().help("Forwarding actions")
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(rule.endpoint).foregroundStyle(Workbench.accent)
                    Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                    Text(rule.destination).foregroundStyle(.secondary)
                }.font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                Text("via \(profile?.connectionSummary ?? "Choose a host in Edit")")
                    .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            Divider().overlay(Workbench.line)
            HStack(spacing: 7) {
                Circle().fill(state.phase == .listening ? Workbench.accent : state.phase == .failed ? .orange : .gray)
                    .frame(width: 6, height: 6)
                Text(state.phase.rawValue).font(.system(size: 11, weight: .medium))
                if state.phase == .listening {
                    Text("· \(state.active) active").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if state.running {
                    Button { store.stop(rule.id) } label: { Label("Stop", systemImage: "stop.fill") }
                        .disabled(state.phase == .stopping)
                } else {
                    Button { store.start(rule, profile: profile) } label: { Label("Start", systemImage: "play.fill") }
                        .disabled(profile == nil)
                }
            }.controlSize(.small)
            if let error = state.error {
                Text(error).font(.system(size: 11)).foregroundStyle(.orange).textSelection(.enabled)
            } else if state.phase == .listening {
                Text("Remote connections open when a local app connects.")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }.padding(18).background(Workbench.sidebar, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(state.phase == .listening ? Workbench.accent.opacity(0.3) : Workbench.line))
    }
}

private struct ForwardingEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: ForwardRule
    let profiles: [HostProfile]
    let onSave: (ForwardRule) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Local Port Forwarding").font(.title2.weight(.semibold))
            Text("Connect to a remote service using a port on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
            Form {
                TextField("Name", text: $rule.name, prompt: Text("Development web app"))
                Picker("Connect through", selection: $rule.hostID) {
                    if !profiles.contains(where: { $0.id == rule.hostID }) { Text("Host removed").tag(rule.hostID) }
                    ForEach(profiles) { Text("\($0.displayName) · \($0.shellLabel)").tag($0.id) }
                }
                Section("This Mac") {
                    LabeledContent("Listen address", value: "127.0.0.1")
                    TextField("Local port", value: $rule.localPort, format: .number.grouping(.never))
                }
                Section("Destination reached from the remote host") {
                    TextField("Address", text: $rule.remoteHost, prompt: Text("127.0.0.1"))
                    TextField("Remote port", value: $rule.remotePort, format: .number.grouping(.never))
                }
            }.formStyle(.grouped)
            Text("Use 127.0.0.1 for a service on the selected host, or its reachable hostname / IP for another machine. SSM uses native AWS port forwarding and requires permission for the AWS port forwarding session document.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Forwarding") { onSave(rule); dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(!rule.isValid || !profiles.contains { $0.id == rule.hostID })
            }
        }.padding(24).frame(width: 490).preferredColorScheme(.dark).tint(Workbench.accent)
    }
}
