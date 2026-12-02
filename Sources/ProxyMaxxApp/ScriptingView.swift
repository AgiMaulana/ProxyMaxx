import SwiftUI
import FlowKit
import RuleKit

/// The Scripting list: JavaScript that runs over matched requests and responses.
///
/// A rule matches like every other tool (URL pattern, style, optional method), then runs
/// a request script before the request is dialled and a response script on what came
/// back. Either phase can be empty, so a rule can rewrite only one side.
struct ScriptingView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: ScriptRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: ScriptRule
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
            ScriptEditorView(rule: target.rule, isNew: target.isNew) { saved in
                if target.isNew {
                    rules.addScriptRule(saved)
                } else {
                    rules.updateScriptRule(saved)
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
        return rules.scriptRules.enumerated().compactMap { index, rule in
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
            get: { rules.isScriptingEnabled },
            set: { value in
                rules.isScriptingEnabled = value
                onApply()
            }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("scripting.title").font(.title2).bold()

            Toggle("scripting.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)

            Spacer()

            Button("scripting.newRule", action: newRule)
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField("scripting.filterPlaceholder", text: $filterText)
                .textFieldStyle(.roundedBorder)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("scripting.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("scripting.order") { row in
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
            TableColumn("common.method") { row in
                Text(row.rule.method.displayName)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(65)
            TableColumn("scripting.matchStyleColumn") { row in
                Text(row.rule.matchStyle.displayName)
                    .lineLimit(1)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(110)
            TableColumn("scripting.matchingURLs") { row in
                Text(row.rule.url)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.url)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 160, ideal: 280)
            TableColumn("scripting.phases") { row in
                Text(verbatim: phases(row.rule))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 140)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("scripting.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("scripting.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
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

    /// What the row shows in the phase column: which halves of the exchange the rule edits.
    private func phases(_ rule: ScriptRule) -> String {
        switch (rule.hasRequestScript, rule.hasResponseScript) {
        case (true, true): return "request + response"
        case (true, false): return "request"
        case (false, true): return "response"
        default: return "—"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(rules.scriptRules.isEmpty ? "scripting.empty" : "scripting.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.scriptRules.isEmpty {
                Button("scripting.newRule", action: newRule)
            } else {
                Button("scripting.clearFilters") { filterText = "" }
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

            Menu("scripting.reorder") {
                Button("scripting.moveUp") { move(selection, by: -1) }.disabled(selection.count != 1)
                Button("scripting.moveDown") { move(selection, by: 1) }.disabled(selection.count != 1)
            }

            Spacer()

            Text("scripting.help")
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
        editing = EditorTarget(rule: ScriptRule(), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let rule = rules.scriptRules.first(where: { ids.contains($0.id) }) else { return }
        editing = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateScriptRule(id: id) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeScriptRules(ids: ids)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setScriptRule(id: id, enabled: enabled) }
        onApply()
    }

    private func move(_ ids: Set<UUID>, by offset: Int) {
        guard ids.count == 1, let id = ids.first else { return }
        rules.moveScriptRule(id: id, by: offset)
        onApply()
    }
}

/// Create or edit one scripting rule: what to match, and the two scripts.
struct ScriptEditorView: View {
    let rule: ScriptRule
    let isNew: Bool
    var onSave: (ScriptRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ScriptRule
    @State private var validationMessage: String?
    @State private var editingPhase: Phase = .request

    private enum Phase: String, CaseIterable, Identifiable {
        case request, response
        var id: String { rawValue }
    }

    private static let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    init(rule: ScriptRule, isNew: Bool, onSave: @escaping (ScriptRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: rule)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "scripting.newRuleTitle" : "scripting.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    scriptCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 760, height: 640)
    }

    private var matchingCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("scripting.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("scripting.url") {
                    TextField("scripting.urlPlaceholder", text: $draft.url)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                HStack(spacing: 16) {
                    labeledField("scripting.matchStyle") {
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
                Toggle("scripting.includeSubpaths", isOn: $draft.includePath)
                Text(draft.matchStyle.help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var scriptCard: some View {
        GroupBox("scripting.scripts") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("", selection: $editingPhase) {
                    Text("scripting.phase.request").tag(Phase.request)
                    Text("scripting.phase.response").tag(Phase.response)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                HStack {
                    Text(editingPhase == .request ? "scripting.requestHelp" : "scripting.responseHelp")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("scripting.insertTemplate") { insertTemplate() }
                        .font(.caption)
                }

                MockResponseTextView(
                    text: editingPhase == .request ? $draft.requestScript : $draft.responseScript,
                    isEditable: true,
                    findJump: nil,
                    issue: nil
                )
                .frame(minHeight: 220, maxHeight: .infinity)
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

    private func insertTemplate() {
        switch editingPhase {
        case .request:
            draft.requestScript = ScriptTemplate.request
        case .response:
            draft.responseScript = ScriptTemplate.response
        }
    }

    private func save() {
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.url.isEmpty else {
            validationMessage = L10n.string("scripting.urlRequired")
            return
        }
        guard draft.hasRequestScript || draft.hasResponseScript else {
            validationMessage = L10n.string("scripting.scriptRequired")
            return
        }
        onSave(draft)
        dismiss()
    }
}
