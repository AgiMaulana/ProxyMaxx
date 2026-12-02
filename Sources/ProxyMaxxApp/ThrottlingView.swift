import SwiftUI
import FlowKit
import RuleKit

/// The Network Throttling list: push matched traffic through a slower link.
///
/// Each rule names a URL pattern and the link a match travels over — a download ceiling,
/// an upload ceiling and a round-trip delay. Rules match the same way Map Remote and the
/// Allow/Block lists do, and the first match wins in list order. Throttling is not a
/// verdict: a throttled request is still forwarded, mapped or blocked exactly as it would
/// be otherwise; only the speed of the bytes changes.
struct ThrottlingView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: ThrottlingRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: ThrottlingRule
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
        .frame(minWidth: 780, idealWidth: 980, maxWidth: 980,
               minHeight: 480, idealHeight: 560, maxHeight: 700)
        .sheet(item: $editing) { target in
            ThrottlingEditorView(rule: target.rule, isNew: target.isNew) { saved in
                if target.isNew {
                    rules.addThrottlingRule(saved)
                } else {
                    rules.updateThrottlingRule(saved)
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
        return rules.throttlingRules.enumerated().compactMap { index, rule in
            guard !needle.isEmpty
                ? rule.url.lowercased().contains(needle)
                    || rule.name.lowercased().contains(needle)
                    || rule.profile.displaySummary.lowercased().contains(needle)
                : true
            else { return nil }
            return RuleRow(rule: rule, order: index + 1)
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { rules.isThrottlingEnabled },
            set: { value in
                rules.isThrottlingEnabled = value
                onApply()
            }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("throttling.title").font(.title2).bold()

            Toggle("throttling.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)

            Spacer()

            Button("throttling.newRule", action: newRule)
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField("throttling.filterPlaceholder", text: $filterText)
                .textFieldStyle(.roundedBorder)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("throttling.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("throttling.order") { row in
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
            TableColumn("throttling.matchingURLs") { row in
                Text(row.rule.url)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.url)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 150, ideal: 240)
            TableColumn("throttling.profile") { row in
                Text(row.rule.profile.displaySummary)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.profile.displaySummary)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 160, ideal: 220)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("throttling.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("throttling.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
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
            Text(rules.throttlingRules.isEmpty ? "throttling.empty" : "throttling.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.throttlingRules.isEmpty {
                Button("throttling.newRule", action: newRule)
            } else {
                Button("throttling.clearFilters") { filterText = "" }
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

            Menu("throttling.reorder") {
                Button("throttling.moveUp") { move(selection, by: -1) }.disabled(selection.count != 1)
                Button("throttling.moveDown") { move(selection, by: 1) }.disabled(selection.count != 1)
            }

            Spacer()

            Text("throttling.help")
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
        editing = EditorTarget(rule: ThrottlingRule(), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let rule = rules.throttlingRules.first(where: { ids.contains($0.id) }) else { return }
        editing = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateThrottlingRule(id: id) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeThrottlingRules(ids: ids)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setThrottlingRule(id: id, enabled: enabled) }
        onApply()
    }

    private func move(_ ids: Set<UUID>, by offset: Int) {
        guard ids.count == 1, let id = ids.first else { return }
        rules.moveThrottlingRule(id: id, by: offset)
        onApply()
    }
}

/// Create or edit one Network Throttling rule: what to match, and the link to match it to.
struct ThrottlingEditorView: View {
    let rule: ThrottlingRule
    let isNew: Bool
    var onSave: (ThrottlingRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ThrottlingRule
    /// The two rates are edited in kbps, which is how a link is described; the rule keeps
    /// bytes per second so the pacer needs no conversion.
    @State private var downloadText: String
    @State private var uploadText: String
    @State private var latencyText: String
    @State private var validationMessage: String?

    private static let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    init(rule: ThrottlingRule, isNew: Bool, onSave: @escaping (ThrottlingRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: rule)
        _downloadText = State(initialValue: Self.rateText(rule.profile.downBytesPerSecond))
        _uploadText = State(initialValue: Self.rateText(rule.profile.upBytesPerSecond))
        _latencyText = State(initialValue: "\(rule.profile.latencyMilliseconds)")
    }

    /// A zero rate shows as an empty field, which reads as "no limit" rather than `0`.
    private static func rateText(_ bytesPerSecond: Int) -> String {
        bytesPerSecond > 0 ? "\(ThrottlingProfile.kbps(fromBytesPerSecond: bytesPerSecond))" : ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "throttling.newRuleTitle" : "throttling.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    profileCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 620, height: 560)
    }

    private var matchingCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("throttling.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("throttling.url") {
                    TextField("throttling.urlPlaceholder", text: $draft.url)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                HStack(spacing: 16) {
                    labeledField("throttling.matchStyle") {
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
                Toggle("throttling.includeSubpaths", isOn: $draft.includePath)
                Text(draft.matchStyle.help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var profileCard: some View {
        GroupBox("throttling.profile") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    labeledField("throttling.download") {
                        HStack(spacing: 6) {
                            TextField("throttling.unlimited", text: $downloadText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                                .font(.system(.body, design: .monospaced))
                            Text("throttling.kbps")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    labeledField("throttling.upload") {
                        HStack(spacing: 6) {
                            TextField("throttling.unlimited", text: $uploadText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                                .font(.system(.body, design: .monospaced))
                            Text("throttling.kbps")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    labeledField("throttling.latency") {
                        HStack(spacing: 6) {
                            TextField("0", text: $latencyText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                                .font(.system(.body, design: .monospaced))
                            Text("throttling.ms")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text("throttling.profileHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                labeledField("throttling.presets") {
                    HStack(spacing: 8) {
                        ForEach(ThrottlingPreset.allCases, id: \.self) { preset in
                            Button(preset.title) { applyPreset(preset) }
                                .controlSize(.small)
                        }
                    }
                }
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

    private func applyPreset(_ preset: ThrottlingPreset) {
        let profile = preset.profile
        draft.profile = profile
        downloadText = Self.rateText(profile.downBytesPerSecond)
        uploadText = Self.rateText(profile.upBytesPerSecond)
        latencyText = "\(profile.latencyMilliseconds)"
    }

    private func save() {
        draft.url = draft.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.url.isEmpty else {
            validationMessage = L10n.string("throttling.urlRequired")
            return
        }
        guard let download = parseRate(downloadText), let upload = parseRate(uploadText) else {
            validationMessage = L10n.string("throttling.rateInvalid")
            return
        }
        let latency = latencyText.trimmingCharacters(in: .whitespaces).isEmpty
            ? 0
            : Int(latencyText.trimmingCharacters(in: .whitespaces))
        guard let latency, (0...600_000).contains(latency) else {
            validationMessage = L10n.string("throttling.latencyInvalid")
            return
        }
        draft.profile = ThrottlingProfile(
            downBytesPerSecond: download,
            upBytesPerSecond: upload,
            latencyMilliseconds: latency
        )
        onSave(draft)
        dismiss()
    }

    /// An empty field means unlimited; a positive integer is kbps. Anything else is a typo
    /// worth refusing rather than silently reading as zero.
    private func parseRate(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 0 }
        guard let kbps = Int(trimmed), kbps >= 0 else { return nil }
        return ThrottlingProfile.bytesPerSecond(fromKbps: kbps)
    }
}
