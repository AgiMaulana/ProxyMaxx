import SwiftUI
import FlowKit
import RuleKit

/// The Map Remote list: send a matched request to another origin instead of the network
/// address its URL names.
///
/// The other half of Local Override. A Map Local answer comes from disk; a Map Remote
/// answer comes from wherever the rule points, usually a local build or a staging host.
/// Rules match the same way Map Local and the Allow/Block lists do, and the first match
/// wins in list order.
struct MapRemoteView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: MapRemoteRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: MapRemoteRule
        let order: Int
        var id: UUID { rule.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            filterBar
            ruleTable
            Divider()
            footer
        }
        .frame(minWidth: 820, idealWidth: 1_020, maxWidth: 1_020,
               minHeight: 520, idealHeight: 600, maxHeight: 700)
        .sheet(item: $editing) { target in
            MapRemoteEditorView(rule: target.rule, isNew: target.isNew) { saved in
                if target.isNew {
                    rules.addMapRemoteRule(saved)
                } else {
                    rules.updateMapRemoteRule(saved)
                }
                selection = [saved.id]
                onApply()
            }
        }
        .onChange(of: visibleRows.map(\.id)) { _, ids in selection.formIntersection(ids) }
    }

    // MARK: - Data

    private var visibleRows: [RuleRow] {
        let needle = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        return rules.mapRemoteRules.enumerated().compactMap { index, rule in
            guard !needle.isEmpty
                ? rule.url.lowercased().contains(needle)
                    || rule.name.lowercased().contains(needle)
                    || rule.destination.displayName.lowercased().contains(needle)
                : true
            else { return nil }
            return RuleRow(rule: rule, order: index + 1)
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { rules.isMapRemoteEnabled },
            set: { value in
                rules.isMapRemoteEnabled = value
                onApply()
            }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("mapRemote.title").font(.title2).bold()

            Toggle("mapRemote.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)

            Spacer()

            Button("mapRemote.newRule", action: newRule)
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField("mapRemote.filterPlaceholder", text: $filterText)
                .textFieldStyle(.roundedBorder)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("mapRemote.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("mapRemote.order") { row in
                Text(verbatim: "\(row.order)")
                    .monospacedDigit()
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(38)
            TableColumn("common.name") { row in
                Text(row.rule.displayName)
                    .lineLimit(1)
                    .help(row.rule.displayName)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 100, ideal: 150, max: 220)
            TableColumn("common.method") { row in
                Text(row.rule.method.displayName)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(65)
            TableColumn("mapRemote.matchStyleColumn") { row in
                Text(row.rule.matchStyle.displayName)
                    .lineLimit(1)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(110)
            TableColumn("mapRemote.matchingURLs") { row in
                Text(row.rule.url)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.url)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 150, ideal: 240)
            TableColumn("mapRemote.destination") { row in
                Text(row.rule.destination.displayName)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.destination.displayName)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 140, ideal: 200)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("mapRemote.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("mapRemote.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
            Divider()
            Button("common.delete", role: .destructive) { delete(ids) }.disabled(ids.isEmpty)
        } primaryAction: { ids in
            editSelection(ids)
        }
        .onDeleteCommand { delete(selection) }
        .overlay {
            if visibleRows.isEmpty { emptyState }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(rules.mapRemoteRules.isEmpty ? "mapRemote.empty" : "mapRemote.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.mapRemoteRules.isEmpty {
                Button("mapRemote.newRule", action: newRule)
            } else {
                Button("mapRemote.clearFilters") { filterText = "" }
            }
        }
        .padding(24)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button { editSelection(selection) } label: { Label("common.edit", systemImage: "pencil") }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(selection.count != 1)
            Button { duplicate(selection) } label: { Label("common.duplicate", systemImage: "plus.square.on.square") }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(selection.isEmpty)
            Button { delete(selection) } label: { Label("common.delete", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(selection.isEmpty)

            Menu("mapRemote.reorder") {
                Button("mapRemote.moveUp") { move(selection, by: -1) }.disabled(selection.count != 1)
                Button("mapRemote.moveDown") { move(selection, by: 1) }.disabled(selection.count != 1)
            }

            Spacer()

            Text("mapRemote.help")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer()

            Button("common.done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Actions

    private func newRule() {
        editing = EditorTarget(rule: MapRemoteRule(), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let rule = rules.mapRemoteRules.first(where: { ids.contains($0.id) }) else { return }
        editing = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateMapRemoteRule(id: id) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeMapRemoteRules(ids: ids)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setMapRemoteRule(id: id, enabled: enabled) }
        onApply()
    }

    private func move(_ ids: Set<UUID>, by offset: Int) {
        guard ids.count == 1, let id = ids.first else { return }
        rules.moveMapRemoteRule(id: id, by: offset)
        onApply()
    }
}

/// Create or edit one Map Remote rule: what to match, and the origin to send it to.
struct MapRemoteEditorView: View {
    let rule: MapRemoteRule
    let isNew: Bool
    var onSave: (MapRemoteRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: MapRemoteRule
    @State private var portText: String
    @State private var pathText: String
    @State private var validationMessage: String?

    private static let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    init(rule: MapRemoteRule, isNew: Bool, onSave: @escaping (MapRemoteRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: rule)
        _portText = State(initialValue: "\(rule.destination.port)")
        _pathText = State(initialValue: rule.destination.path ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "mapRemote.newRuleTitle" : "mapRemote.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    destinationCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 620, height: 540)
    }

    private var matchingCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("mapRemote.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("mapRemote.url") {
                    TextField("mapRemote.urlPlaceholder", text: $draft.url)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                HStack(spacing: 16) {
                    labeledField("mapRemote.matchStyle") {
                        Picker("", selection: $draft.matchStyle) {
                            ForEach(URLMatchStyle.allCases, id: \.self) { style in
                                Text(style.displayName).tag(style)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                    }
                    labeledField("common.method") {
                        Picker("", selection: Binding(
                            get: { draft.method.displayName == "ANY" ? "" : draft.method.displayName },
                            set: { draft.method = MethodMatch($0) }
                        )) {
                            ForEach(Self.methods, id: \.self) { method in
                                Text(method.isEmpty ? "ANY" : method).tag(method)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 110)
                    }
                }
                Toggle("mapRemote.includeSubpaths", isOn: $draft.includePath)
                Text(draft.matchStyle.help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var destinationCard: some View {
        GroupBox("mapRemote.destination") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    labeledField("mapRemote.scheme") {
                        Picker("", selection: Binding(
                            get: { draft.destination.scheme },
                            set: { newScheme in
                                // A port left at the old scheme's default follows the new one.
                                let previousDefault = MapRemoteDestination.defaultPort(forScheme: draft.destination.scheme)
                                draft.destination.scheme = newScheme
                                if Int(portText) == previousDefault {
                                    draft.destination.port = MapRemoteDestination.defaultPort(forScheme: newScheme)
                                    portText = "\(draft.destination.port)"
                                }
                            }
                        )) {
                            Text(verbatim: "https").tag("https")
                            Text(verbatim: "http").tag("http")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 150)
                    }
                    labeledField("mapRemote.host") {
                        TextField("mapRemote.hostPlaceholder", text: $draft.destination.host)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }
                }
                HStack(spacing: 16) {
                    labeledField("mapRemote.port") {
                        TextField("443", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                            .font(.system(.body, design: .monospaced))
                    }
                    labeledField("mapRemote.path") {
                        TextField("mapRemote.pathPlaceholder", text: $pathText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                    }
                }
                Text("mapRemote.destinationHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                Toggle("mapRemote.keepOriginalHost", isOn: $draft.keepsOriginalHost)
                Text("mapRemote.keepOriginalHostHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private func labeledField<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }

    private var footer: some View {
        HStack {
            if let validationMessage {
                Text(validationMessage).font(.caption).foregroundStyle(.red)
            }
            Spacer()
            Button("common.cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("common.save") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(18)
    }

    private func save() {
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.url.isEmpty else {
            validationMessage = L10n.string("mapRemote.urlRequired")
            return
        }
        draft.destination.host = draft.destination.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.destination.host.isEmpty else {
            validationMessage = L10n.string("mapRemote.hostRequired")
            return
        }
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? MapRemoteDestination.defaultPort(forScheme: draft.destination.scheme)
        guard (1..<65536).contains(port) else {
            validationMessage = L10n.string("mapRemote.portInvalid")
            return
        }
        draft.destination.port = port
        let trimmedPath = pathText.trimmingCharacters(in: .whitespaces)
        draft.destination.path = trimmedPath.isEmpty ? nil : trimmedPath
        onSave(draft)
        dismiss()
    }
}
