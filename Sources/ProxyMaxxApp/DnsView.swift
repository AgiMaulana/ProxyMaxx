import SwiftUI
import FlowKit
import RuleKit

/// The DNS Spoofing list: send a host name's dial to another address without changing
/// what the client asked for.
///
/// The captured request, the `Host` header and TLS SNI keep naming the original host, so
/// a spoofed HTTPS request to a local build verifies against the local root CA. Rules
/// match the same way Map Local does, and the first match in list order wins.
struct DnsView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: DnsRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: DnsRule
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
        .frame(minWidth: 780, idealWidth: 960, maxWidth: 960,
               minHeight: 420, idealHeight: 520, maxHeight: 640)
        .sheet(item: $editing) { target in
            DnsEditorView(rule: target.rule, isNew: target.isNew) { saved in
                if target.isNew {
                    rules.addDnsRule(saved)
                } else {
                    rules.updateDnsRule(saved)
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
        return rules.dnsRules.enumerated().compactMap { index, rule in
            guard !needle.isEmpty
                ? rule.host.lowercased().contains(needle)
                    || rule.name.lowercased().contains(needle)
                    || rule.targetHost.lowercased().contains(needle)
                : true
            else { return nil }
            return RuleRow(rule: rule, order: index + 1)
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { rules.isDnsSpoofingEnabled },
            set: { value in
                rules.isDnsSpoofingEnabled = value
                onApply()
            }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Label("dns.title", systemImage: "network.badge.shield.half.filled")
                .font(.headline)
            Text("dns.subtitle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Toggle("dns.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)
            Button { newRule() } label: { Label("dns.newRule", systemImage: "plus") }
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(12)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("dns.filterPlaceholder", text: $filterText)
                .textFieldStyle(.plain)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("dns.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("dns.order") { row in
                Text(verbatim: "\(row.order)")
                    .monospacedDigit()
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(34)
            TableColumn("dns.enabledColumn") { row in
                Image(systemName: row.rule.isEnabled ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(row.rule.isEnabled ? Color.accentColor : .secondary)
            }
            .width(48)
            TableColumn("common.name") { row in
                Text(row.rule.displayName)
                    .lineLimit(1)
                    .help(row.rule.displayName)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 110, ideal: 170, max: 240)
            TableColumn("dns.matchStyleColumn") { row in
                Text(row.rule.matchStyle.displayName)
                    .lineLimit(1)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(110)
            TableColumn("dns.host") { row in
                Text(row.rule.host)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.host)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 150, ideal: 220)
            TableColumn("dns.target") { row in
                Text(row.rule.targetDescription)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.targetDescription)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 130, ideal: 200)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("dns.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("dns.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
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
            Text(rules.dnsRules.isEmpty ? "dns.empty" : "dns.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.dnsRules.isEmpty {
                Button("dns.newRule", action: newRule)
            } else {
                Button("dns.clearFilters") { filterText = "" }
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

            Spacer()

            Text("dns.help")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Button("common.done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(12)
    }

    // MARK: - Actions

    private func newRule() {
        editing = EditorTarget(rule: DnsRule(), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let id = ids.first,
              let rule = rules.dnsRules.first(where: { $0.id == id }) else { return }
        editing = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateDnsRule(id: id) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeDnsRules(ids: ids)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setDnsRule(id: id, enabled: enabled) }
        onApply()
    }
}

/// Create or edit one DNS Spoofing rule: which host matches, and the address to dial.
struct DnsEditorView: View {
    let rule: DnsRule
    let isNew: Bool
    var onSave: (DnsRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: DnsRule
    @State private var validationMessage: String?

    init(rule: DnsRule, isNew: Bool, onSave: @escaping (DnsRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: rule)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "dns.newRuleTitle" : "dns.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    targetCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 560, height: 400)
    }

    private var matchingCard: some View {
        GroupBox("dns.matching") {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("dns.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("dns.host") {
                    TextField("dns.hostPlaceholder", text: $draft.host)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                labeledField("dns.matchStyle") {
                    Picker("", selection: $draft.matchStyle) {
                        ForEach(URLMatchStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                Text("dns.hostHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("dns.enabledColumn", isOn: $draft.isEnabled)
            }
            .padding(6)
        }
    }

    private var targetCard: some View {
        GroupBox("dns.target") {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("dns.target") {
                    TextField("dns.targetPlaceholder", text: $draft.targetHost)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                Text("dns.targetHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
            Button("common.cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(isNew ? "common.create" : "common.save") { save() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(12)
    }

    private func save() {
        var candidate = draft
        candidate.host = candidate.host.trimmingCharacters(in: .whitespaces)
        candidate.targetHost = candidate.targetHost.trimmingCharacters(in: .whitespaces)
        guard candidate.isActionable else {
            validationMessage = L10n.string("dns.invalidRule")
            return
        }
        onSave(candidate)
        dismiss()
    }
}
