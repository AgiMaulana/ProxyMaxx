import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FlowKit
import RuleKit

/// The Reverse Proxy list: a local port that forwards to a fixed upstream.
///
/// For a client that cannot be pointed at a proxy — a CLI tool, an embedded runtime, an
/// Android TV box — point it at `http://localhost:<local port>` instead. The listener
/// terminates the connection, dials the entry's upstream, and the exchange is captured
/// and filtered like any other flow, so Map Local and the rest still apply.
struct InletView: View {
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var editing: EditorTarget?
    @State private var filterText = ""
    @State private var importPreview: InletImportPreview?
    @State private var errorMessage: String?

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: InletRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: InletRule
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
        .frame(minWidth: 760, idealWidth: 940, maxWidth: 940,
               minHeight: 420, idealHeight: 520, maxHeight: 640)
        .sheet(item: $editing) { target in
            InletEditorView(
                rule: target.rule,
                isNew: target.isNew,
                siblings: rules.inletRules.filter { $0.id != target.rule.id }
            ) { saved in
                if target.isNew {
                    rules.addInletRule(saved)
                } else {
                    rules.updateInletRule(saved)
                }
                selection = [saved.id]
                onApply()
            }
        }
        .sheet(item: $importPreview) { preview in
            InletImportPreviewView(preview: preview) {
                for entry in preview.entries { rules.addInletRule(entry.rule) }
                selection = Set(preview.entries.map(\.rule.id))
                onApply()
            }
        }
        .alert("inlet.importErrorTitle", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("common.ok", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onChange(of: visibleRows.map(\.id)) { _, ids in selection.formIntersection(ids) }
    }

    // MARK: - Data

    private var visibleRows: [RuleRow] {
        let filtered = rules.inletRules.enumerated().filter { _, rule in
            guard !filterText.isEmpty else { return true }
            let needle = filterText.lowercased()
            return rule.displayName.lowercased().contains(needle)
                || rule.upstreamDescription.lowercased().contains(needle)
                || "\(rule.localPort)".contains(needle)
                || (rule.clientIdentityName?.lowercased().contains(needle) ?? false)
        }
        return filtered.map { RuleRow(rule: $0.element, order: $0.offset + 1) }
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Label("inlet.title", systemImage: "arrow.left.arrow.right")
                .font(.headline)
            Text("inlet.pointClient")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Toggle("inlet.enabled", isOn: $rules.isInletEnabled)
                .toggleStyle(.switch)
                .onChange(of: rules.isInletEnabled) { _, _ in onApply() }
            Menu("inlet.import") {
                Button("inlet.importProxyman") {
                    InletImportChooser.choose(
                        .proxyman,
                        existing: rules.inletRules,
                        preview: { importPreview = $0 },
                        failed: { errorMessage = $0 }
                    )
                }
                Button("inlet.importCharles") {
                    InletImportChooser.choose(
                        .charles,
                        existing: rules.inletRules,
                        preview: { importPreview = $0 },
                        failed: { errorMessage = $0 }
                    )
                }
            }
            Button { newRule() } label: { Label("inlet.newRule", systemImage: "plus") }
                .keyboardShortcut("n", modifiers: .command)
        }
        .padding(12)
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("inlet.filterPlaceholder", text: $filterText)
                .textFieldStyle(.plain)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("inlet.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $selection) {
            TableColumn("inlet.order") { row in
                Text(verbatim: "\(row.order)")
                    .monospacedDigit()
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(34)
            TableColumn("inlet.enabledColumn") { row in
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
            TableColumn("inlet.localPort") { row in
                Text(verbatim: row.rule.localPort == 0 ? "auto" : "\(row.rule.localPort)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(90)
            TableColumn("inlet.upstream") { row in
                Text(row.rule.upstreamDescription)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.upstreamDescription)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 160, ideal: 260)
            TableColumn("inlet.clientHost") { row in
                Text(row.rule.keepsClientHost ? "inlet.preserved" : "inlet.rewritten")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 130)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("inlet.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("inlet.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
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
            Text(rules.inletRules.isEmpty ? "inlet.empty" : "inlet.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.inletRules.isEmpty {
                Button("inlet.newRule", action: newRule)
            } else {
                Button("inlet.clearFilters") { filterText = "" }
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

            Text("inlet.help")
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
        editing = EditorTarget(rule: InletRule(name: "", localPort: 0), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let id = ids.first,
              let rule = rules.inletRules.first(where: { $0.id == id }) else { return }
        editing = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids {
            guard var copy = rules.inletRules.first(where: { $0.id == id }) else { continue }
            copy.id = UUID()
            // A duplicate on a fixed port would fight its source for it.
            copy.localPort = 0
            copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
            if let password = InletClientIdentityKeychain.password(for: id) {
                try? InletClientIdentityKeychain.setPassword(password, for: copy.id)
            }
            rules.addInletRule(copy)
        }
        onApply()
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids { InletClientIdentityKeychain.removePassword(for: id) }
        rules.removeInletRules(ids: ids)
        selection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids {
            guard var rule = rules.inletRules.first(where: { $0.id == id }) else { continue }
            rule.isEnabled = enabled
            rules.updateInletRule(rule)
        }
        onApply()
    }
}

/// The create/edit form for one Reverse Proxy entry.
struct InletEditorView: View {
    let rule: InletRule
    let isNew: Bool
    let siblings: [InletRule]
    var onSave: (InletRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: InletRule
    @State private var localPortText: String
    @State private var clientPassword: String
    @State private var validationMessage: String?

    init(rule: InletRule, isNew: Bool, siblings: [InletRule], onSave: @escaping (InletRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.siblings = siblings
        self.onSave = onSave
        _draft = State(initialValue: rule)
        _localPortText = State(initialValue: rule.localPort == 0 ? "" : "\(rule.localPort)")
        _clientPassword = State(
            initialValue: InletClientIdentityKeychain.password(for: rule.id) ?? ""
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "inlet.newRuleTitle" : "inlet.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    entryCard
                    upstreamCard
                    clientIdentityCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 560, height: 560)
    }

    private var entryCard: some View {
        GroupBox("inlet.listener") {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("inlet.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("inlet.localPort") {
                    HStack(spacing: 10) {
                        TextField("inlet.localPortPlaceholder", text: $localPortText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                            .font(.system(.body, design: .monospaced))
                        Toggle("inlet.automaticPort", isOn: Binding(
                            get: { localPortText.isEmpty },
                            set: { isAutomatic in
                                if isAutomatic {
                                    localPortText = ""
                                }
                            }
                        ))
                        .toggleStyle(.checkbox)
                    }
                }
                Text("inlet.localPortHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("inlet.enabledColumn", isOn: $draft.isEnabled)
            }
            .padding(6)
        }
    }

    private var upstreamCard: some View {
        GroupBox("inlet.upstream") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 16) {
                    labeledField("inlet.scheme") {
                        Picker("", selection: Binding(
                            get: { draft.upstreamScheme },
                            set: { scheme in
                                let previousDefault = InletRule.defaultPort(forScheme: draft.upstreamScheme)
                                draft.upstreamScheme = scheme
                                if draft.upstreamPort == previousDefault {
                                    draft.upstreamPort = InletRule.defaultPort(forScheme: scheme)
                                }
                            }
                        )) {
                            Text(verbatim: "https").tag("https")
                            Text(verbatim: "http").tag("http")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 140)
                    }
                    labeledField("inlet.port") {
                        TextField("443", text: Binding(
                            get: { "\(draft.upstreamPort)" },
                            set: { draft.upstreamPort = Int($0) ?? draft.upstreamPort }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .font(.system(.body, design: .monospaced))
                    }
                }
                labeledField("inlet.host") {
                    TextField("inlet.hostPlaceholder", text: $draft.upstreamHost)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                Text("inlet.schemeHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                Toggle("inlet.keepClientHost", isOn: $draft.keepsClientHost)
                Text("inlet.keepClientHostHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var clientIdentityCard: some View {
        GroupBox("inlet.clientCertificate") {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("inlet.clientCertificateFile") {
                    HStack(spacing: 8) {
                        TextField("inlet.clientCertificatePlaceholder", text: certificatePath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                        Button("inlet.chooseFile") { chooseCertificate() }
                    }
                }
                Text("inlet.clientCertificateHelp")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if hasClientCertificate {
                    if !isPKCS12 {
                        labeledField("inlet.clientKeyFile") {
                            HStack(spacing: 8) {
                                TextField("inlet.clientKeyPlaceholder", text: privateKeyPath)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.body, design: .monospaced))
                                Button("inlet.chooseFile") { choosePrivateKey() }
                            }
                        }
                        Text("inlet.clientKeyHelp")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    labeledField("inlet.clientCertificatePassword") {
                        SecureField("inlet.clientCertificatePasswordPlaceholder", text: $clientPassword)
                            .textFieldStyle(.roundedBorder)
                    }
                    Text("inlet.clientCertificatePasswordHelp")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Button("inlet.removeClientCertificate", role: .destructive) {
                        draft.clientCertificatePath = nil
                        draft.clientKeyPath = nil
                        clientPassword = ""
                    }
                }
            }
            .padding(6)
        }
    }

    private var hasClientCertificate: Bool {
        !(draft.clientCertificatePath ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var isPKCS12: Bool {
        guard let path = draft.clientCertificatePath else { return false }
        return ["p12", "pfx"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    private var certificatePath: Binding<String> {
        Binding(
            get: { draft.clientCertificatePath ?? "" },
            set: { draft.clientCertificatePath = $0.isEmpty ? nil : $0 }
        )
    }

    private var privateKeyPath: Binding<String> {
        Binding(
            get: { draft.clientKeyPath ?? "" },
            set: { draft.clientKeyPath = $0.isEmpty ? nil : $0 }
        )
    }

    private func chooseCertificate() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["p12", "pfx", "pem", "crt", "cer"].compactMap {
            UTType(filenameExtension: $0)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.clientCertificatePath = url.path
        if ["p12", "pfx"].contains(url.pathExtension.lowercased()) {
            draft.clientKeyPath = nil
        }
    }

    private func choosePrivateKey() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["pem", "key"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.clientKeyPath = url.path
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
        candidate.upstreamHost = candidate.upstreamHost.trimmingCharacters(in: .whitespaces)
        let trimmedPort = localPortText.trimmingCharacters(in: .whitespaces)
        if trimmedPort.isEmpty {
            candidate.localPort = 0
        } else {
            guard let port = Int(trimmedPort), (1024...65535).contains(port) else {
                validationMessage = L10n.string("inlet.invalidPort")
                return
            }
            candidate.localPort = port
        }
        guard candidate.isActionable else {
            validationMessage = L10n.string("inlet.invalidUpstream")
            return
        }
        if let duplicate = InletMatcher.conflict(port: candidate.localPort, in: siblings, excluding: candidate.id) {
            validationMessage = L10n.format("inlet.portConflict", duplicate.displayName)
            return
        }

        candidate.clientCertificatePath = candidate.clientCertificatePath?
            .trimmingCharacters(in: .whitespaces)
        candidate.clientKeyPath = candidate.clientKeyPath?.trimmingCharacters(in: .whitespaces)
        if candidate.clientCertificatePath?.isEmpty == true { candidate.clientCertificatePath = nil }
        if candidate.clientKeyPath?.isEmpty == true { candidate.clientKeyPath = nil }
        if !candidate.hasClientIdentity { candidate.clientKeyPath = nil }

        do {
            try InletClientIdentityKeychain.setPassword(
                candidate.hasClientIdentity ? clientPassword : nil,
                for: candidate.id
            )
        } catch {
            validationMessage = "\(error)"
            return
        }

        onSave(candidate)
        dismiss()
    }
}
