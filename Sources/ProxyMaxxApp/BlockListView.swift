import SwiftUI
import FlowKit
import RuleKit

/// The Allow and Block lists, in one window.
///
/// Both tools hold the same rule and differ only in what a match does, so they share one
/// list UI and one editor. A block match is refused with the rule's status and message; an
/// allow match exempts the request from every block rule, which is how an exception is
/// carved out of a broad block.
struct BlockListView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var list: RuleStore.RuleList = .block
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: BlockRule
        let list: RuleStore.RuleList
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: BlockRule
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
            BlockEditorView(rule: target.rule, isNew: target.isNew, lists: target.list) { saved in
                if target.isNew {
                    rules.addBlockRule(saved, to: target.list)
                } else {
                    rules.updateBlockRule(saved, in: target.list)
                }
                selection = [saved.id]
                onApply()
            }
        }
        .onChange(of: list) { _, _ in selection = [] }
        .onChange(of: visibleRows.map(\.id)) { _, ids in selection.formIntersection(ids) }
    }

    // MARK: - Data

    private var sourceRules: [BlockRule] { rules.blockRules(list) }

    private var visibleRows: [RuleRow] {
        let needle = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        return sourceRules.enumerated().compactMap { index, rule in
            guard !needle.isEmpty
                ? rule.url.lowercased().contains(needle) || rule.name.lowercased().contains(needle)
                : true
            else { return nil }
            return RuleRow(rule: rule, order: index + 1)
        }
    }

    private var isEnabled: Bool {
        list == .block ? rules.isBlockListEnabled : rules.isAllowListEnabled
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { isEnabled },
            set: { value in
                switch list {
                case .block: rules.isBlockListEnabled = value
                case .allow: rules.isAllowListEnabled = value
                }
                onApply()
            }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("blockList.title").font(.title2).bold()
            Picker("", selection: $list) {
                Text("blockList.block").tag(RuleStore.RuleList.block)
                Text("blockList.allow").tag(RuleStore.RuleList.allow)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)

            Toggle("blockList.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)
                .help(list == .block ? "blockList.enableBlock" : "blockList.enableAllow")

            Spacer()

            Button("blockList.newRule", action: newRule)
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField("blockList.filterPlaceholder", text: $filterText)
                .textFieldStyle(.roundedBorder)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("blockList.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("blockList.order") { row in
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
            TableColumn("blockList.matchStyleColumn") { row in
                Text(row.rule.matchStyle.displayName)
                    .lineLimit(1)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(110)
            TableColumn("blockList.matchingURLs") { row in
                Text(row.rule.url)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.url)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 150, ideal: 260)
            TableColumn("blockList.response") { row in
                Text(blockOnly(row) ? "\(row.rule.statusCode) \(row.rule.message)" : "—")
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(blockOnly(row) ? "\(row.rule.statusCode) \(row.rule.message)" : "")
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 120, ideal: 160)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("blockList.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("blockList.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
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

    /// The response column belongs to the block list: an allow rule never answers.
    private func blockOnly(_ row: RuleRow) -> Bool { list == .block }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Text(sourceRules.isEmpty ? "blockList.empty" : "blockList.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if sourceRules.isEmpty {
                Button("blockList.newRule", action: newRule)
            } else {
                Button("blockList.clearFilters") { filterText = "" }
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

            Menu("blockList.reorder") {
                Button("blockList.moveUp") { move(selection, by: -1) }.disabled(selection.count != 1)
                Button("blockList.moveDown") { move(selection, by: 1) }.disabled(selection.count != 1)
            }

            Spacer()

            Text(list == .block ? "blockList.blockHelp" : "blockList.allowHelp")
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
        editing = EditorTarget(rule: BlockRule(url: ""), list: list, isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let rule = sourceRules.first(where: { ids.contains($0.id) }) else { return }
        editing = EditorTarget(rule: rule, list: list, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateBlockRule(id: id, in: list) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeBlockRules(ids: ids, from: list)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setBlockRule(id: id, in: list, enabled: enabled) }
        onApply()
    }

    private func move(_ ids: Set<UUID>, by offset: Int) {
        guard ids.count == 1, let id = ids.first else { return }
        rules.moveBlockRule(list, id: id, by: offset)
        onApply()
    }
}

/// Create or edit one Allow or Block rule.
///
/// The response fields are hidden for an allow rule: its only effect is to exempt a
/// request, so a status and a body there would be a control that does nothing.
struct BlockEditorView: View {
    let rule: BlockRule
    let isNew: Bool
    let lists: RuleStore.RuleList
    var onSave: (BlockRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: BlockRule
    @State private var statusText: String
    @State private var validationMessage: String?

    private static let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    init(rule: BlockRule, isNew: Bool, lists: RuleStore.RuleList, onSave: @escaping (BlockRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.lists = lists
        self.onSave = onSave
        _draft = State(initialValue: rule)
        _statusText = State(initialValue: "\(rule.statusCode)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "blockList.newRuleTitle" : "blockList.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    if lists == .block { responseCard }
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 620, height: lists == .block ? 560 : 460)
    }

    private var matchingCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("blockList.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("blockList.url") {
                    TextField("blockList.urlPlaceholder", text: $draft.url)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                HStack(spacing: 16) {
                    labeledField("blockList.matchStyle") {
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
                Toggle("blockList.includeSubpaths", isOn: $draft.includePath)
                Text(draft.matchStyle.help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var responseCard: some View {
        GroupBox("blockList.response") {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("blockList.status") {
                    TextField("403", text: $statusText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .font(.system(.body, design: .monospaced))
                }
                labeledField("blockList.body") {
                    TextField("blockList.bodyPlaceholder", text: $draft.message)
                        .textFieldStyle(.roundedBorder)
                }
                Text("blockList.responseHelp")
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
            validationMessage = L10n.string("blockList.urlRequired")
            return
        }
        let status = Int(statusText.trimmingCharacters(in: .whitespaces)) ?? BlockRule.defaultStatusCode
        guard (100..<600).contains(status) else {
            validationMessage = L10n.string("blockList.statusInvalid")
            return
        }
        draft.statusCode = status
        onSave(draft)
        dismiss()
    }
}
