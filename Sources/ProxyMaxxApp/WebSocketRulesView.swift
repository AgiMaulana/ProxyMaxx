import SwiftUI
import FlowKit
import RuleKit

/// The WebSocket rules list: JavaScript that runs over the frames of a connection whose
/// handshake matched.
///
/// Matching is the same URL pattern every other tool uses. A connection is only put on
/// the inspecting path while at least one enabled rule matches it, so every other socket
/// stays on the verbatim relay.
struct WebSocketRulesView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: WebSocketRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: WebSocketRule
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
            WebSocketRuleEditorView(rule: target.rule, isNew: target.isNew) { saved in
                if target.isNew {
                    rules.addWebSocketRule(saved)
                } else {
                    rules.updateWebSocketRule(saved)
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
        return rules.webSocketRules.enumerated().compactMap { index, rule in
            guard !needle.isEmpty
                ? rule.url.lowercased().contains(needle)
                    || rule.name.lowercased().contains(needle)
                : true
            else { return nil }
            return RuleRow(rule: rule, order: index + 1)
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { rules.isWebSocketScriptingEnabled },
            set: { value in
                rules.isWebSocketScriptingEnabled = value
                onApply()
            }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("websocket.title").font(.title2).bold()

            Toggle("websocket.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)

            Spacer()

            Button("websocket.newRule", action: newRule)
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField("websocket.filterPlaceholder", text: $filterText)
                .textFieldStyle(.roundedBorder)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("websocket.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("websocket.order") { row in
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
            .width(min: 100, ideal: 160, max: 240)
            TableColumn("websocket.matchStyleColumn") { row in
                Text(row.rule.matchStyle.displayName)
                    .lineLimit(1)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(110)
            TableColumn("websocket.matchingURLs") { row in
                Text(row.rule.url)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.url)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 160, ideal: 280)
            TableColumn("websocket.frames") { row in
                Text(verbatim: frames(row.rule))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 140)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("websocket.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("websocket.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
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

    /// What the row shows in the frame column: the side and opcode the rule watches.
    private func frames(_ rule: WebSocketRule) -> String {
        let side: String
        switch rule.direction {
        case .both: side = "both"
        case .clientToServer: side = "client→"
        case .serverToClient: side = "server→"
        }
        let opcode = rule.opcodeFilter.isEmpty ? "data" : rule.opcodeFilter
        return "\(side) \(opcode)"
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(rules.webSocketRules.isEmpty ? "websocket.empty" : "websocket.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.webSocketRules.isEmpty {
                Button("websocket.newRule", action: newRule)
            } else {
                Button("websocket.clearFilters") { filterText = "" }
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

            Menu("websocket.reorder") {
                Button("websocket.moveUp") { move(selection, by: -1) }.disabled(selection.count != 1)
                Button("websocket.moveDown") { move(selection, by: 1) }.disabled(selection.count != 1)
            }

            Spacer()

            Text("websocket.help")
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
        editing = EditorTarget(rule: WebSocketRule(), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let rule = rules.webSocketRules.first(where: { ids.contains($0.id) }) else { return }
        editing = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateWebSocketRule(id: id) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeWebSocketRules(ids: ids)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setWebSocketRule(id: id, enabled: enabled) }
        onApply()
    }

    private func move(_ ids: Set<UUID>, by offset: Int) {
        guard ids.count == 1, let id = ids.first else { return }
        rules.moveWebSocketRule(id: id, by: offset)
        onApply()
    }
}

/// Create or edit one WebSocket rule: what to match, which frames, and the script.
struct WebSocketRuleEditorView: View {
    let rule: WebSocketRule
    let isNew: Bool
    var onSave: (WebSocketRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: WebSocketRule
    @State private var validationMessage: String?

    private static let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    private static let opcodes = ["", "text", "binary"]

    init(rule: WebSocketRule, isNew: Bool, onSave: @escaping (WebSocketRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: rule)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "websocket.newRuleTitle" : "websocket.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    frameCard
                    scriptCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 760, height: 680)
    }

    private var matchingCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("websocket.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("websocket.url") {
                    TextField("websocket.urlPlaceholder", text: $draft.url)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                HStack(spacing: 16) {
                    labeledField("websocket.matchStyle") {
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
                Toggle("websocket.includeSubpaths", isOn: $draft.includePath)
                Text(draft.matchStyle.help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var frameCard: some View {
        GroupBox("websocket.frames") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    labeledField("websocket.direction") {
                        Picker("", selection: $draft.direction) {
                            ForEach(WebSocketDirectionFilter.allCases, id: \.self) { filter in
                                Text(filter.displayName).tag(filter)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                    }
                    labeledField("websocket.opcode") {
                        Picker("", selection: $draft.opcode) {
                            ForEach(Self.opcodes, id: \.self) { opcode in
                                Text(opcode.isEmpty ? L10n.string("websocket.opcodeAny") : opcode).tag(opcode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 130)
                    }
                }
                Text("websocket.controlFramesNote")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var scriptCard: some View {
        GroupBox("websocket.script") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("websocket.scriptHelp")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("websocket.insertTemplate") {
                        draft.script = WebSocketTemplate.script
                    }
                    .font(.caption)
                }

                MockResponseTextView(
                    text: $draft.script,
                    isEditable: true,
                    findJump: nil,
                    issue: nil
                )
                .frame(minHeight: 240, maxHeight: .infinity)
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
            }
            .padding(6)
        }
    }

    private func labeledField<Content: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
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
        }
        .padding(18)
    }

    private func save() {
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.opcode = draft.opcode.trimmingCharacters(in: .whitespaces).lowercased()
        guard !draft.url.isEmpty else {
            validationMessage = L10n.string("websocket.urlRequired")
            return
        }
        guard draft.hasScript else {
            validationMessage = L10n.string("websocket.scriptRequired")
            return
        }
        onSave(draft)
        dismiss()
    }
}
