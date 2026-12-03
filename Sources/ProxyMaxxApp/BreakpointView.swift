import SwiftUI
import FlowKit
import RuleKit

/// The Breakpoint window: inspect and edit held exchanges, and manage Breakpoint rules.
struct BreakpointView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case held
        case rules
        var id: String { rawValue }
    }

    @EnvironmentObject var model: AppModel
    @ObservedObject var rules: RuleStore
    var onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var activeTab: Tab
    @State private var selectedPauseID: UUID?
    @State private var ruleSelection: Set<UUID> = []
    @State private var editingRule: EditorTarget?
    @State private var filterText = ""

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: BreakpointRule
        let isNew: Bool
    }

    private struct RuleRow: Identifiable {
        let rule: BreakpointRule
        let order: Int
        var id: UUID { rule.id }
    }

    init(rules: RuleStore, initialTab: Tab? = nil, onApply: @escaping () -> Void) {
        self.rules = rules
        self.onApply = onApply
        _activeTab = State(initialValue: initialTab ?? .held)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if activeTab == .held {
                heldContent
            } else {
                rulesContent
            }
            Divider()
            footer
        }
        .frame(minWidth: 880, idealWidth: 1_040, maxWidth: 1_080,
               minHeight: 560, idealHeight: 660, maxHeight: 780)
        .sheet(item: $editingRule) { target in
            BreakpointEditorView(rule: target.rule, isNew: target.isNew) { saved in
                if target.isNew {
                    rules.addBreakpointRule(saved)
                } else {
                    rules.updateBreakpointRule(saved)
                }
                ruleSelection = [saved.id]
                onApply()
            }
        }
        .onAppear {
            if selectedPauseID == nil {
                selectedPauseID = model.pendingBreakpoints.first?.id
            }
        }
        .onChange(of: model.pendingBreakpoints.map(\.id)) { _, ids in
            if let current = selectedPauseID, ids.contains(current) { return }
            selectedPauseID = ids.first
        }
        .onChange(of: visibleRows.map(\.id)) { _, ids in
            ruleSelection.formIntersection(ids)
        }
    }

    // MARK: - Top Bar

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { rules.isBreakpointEnabled },
            set: { value in
                rules.isBreakpointEnabled = value
                onApply()
            }
        )
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("breakpoint.title").font(.title2).bold()

            Toggle("breakpoint.enabled", isOn: enabledBinding)
                .toggleStyle(.switch)

            Picker("", selection: $activeTab) {
                Text(heldTabTitle).tag(Tab.held)
                Text(rulesTabTitle).tag(Tab.rules)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)

            Spacer()

            if activeTab == .held {
                Button("breakpoint.resumeAll") { model.resumeAllBreakpoints() }
                    .disabled(model.pendingBreakpoints.isEmpty)
                Button("breakpoint.abortAll", role: .destructive) { model.abortAllBreakpoints() }
                    .disabled(model.pendingBreakpoints.isEmpty)
            } else {
                Button("breakpoint.newRule", action: newRule)
                    .keyboardShortcut("n", modifiers: .command)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var heldTabTitle: String {
        let count = model.pendingBreakpoints.count
        return count > 0
            ? L10n.format("breakpoint.tab.heldCount", count)
            : L10n.string("breakpoint.tab.held")
    }

    private var rulesTabTitle: String {
        L10n.format("breakpoint.tab.rulesCount", rules.breakpointRules.count)
    }

    // MARK: - Held Exchanges Tab

    @ViewBuilder
    private var heldContent: some View {
        if model.pendingBreakpoints.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "pause.circle")
                    .font(.system(size: 36))
                    .foregroundStyle(.tertiary)
                Text("breakpoint.held.empty")
                    .font(.headline)
                Text("breakpoint.held.emptyHint")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                if rules.breakpointRules.isEmpty {
                    Button("breakpoint.manageRules") { activeTab = .rules }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else {
            HSplitView {
                heldList
                if let pause = selectedPause {
                    BreakpointPauseDetailView(pause: pause)
                        .id(pause.id)
                } else {
                    Text("breakpoint.held.selectPrompt")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var selectedPause: BreakpointPauseSnapshot? {
        guard let selectedPauseID else { return model.pendingBreakpoints.first }
        return model.pendingBreakpoints.first(where: { $0.id == selectedPauseID }) ?? model.pendingBreakpoints.first
    }

    private var heldList: some View {
        List(selection: $selectedPauseID) {
            ForEach(model.pendingBreakpoints) { pause in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        phaseBadge(pause.phase)
                        Text(pause.request.method)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(MainView.methodColor(pause.request.method))
                        if let status = pause.response?.statusCode {
                            Text(verbatim: "\(status)")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(MainView.statusColor(status))
                        }
                        Spacer()
                    }
                    Text(pause.request.host + pause.request.path)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(pause.ruleName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.vertical, 3)
                .tag(pause.id)
            }
        }
        .frame(minWidth: 230, idealWidth: 270, maxWidth: 330)
    }

    private func phaseBadge(_ phase: BreakpointPhase) -> some View {
        let label: String
        let color: Color
        switch phase {
        case .request:
            label = "REQ"
            color = .blue
        case .response:
            label = "RESP"
            color = .green
        case .tunnel:
            label = "TUNNEL"
            color = .orange
        }
        return Text(verbatim: label)
            .font(.system(.caption2, design: .monospaced).weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: - Rules Tab

    private var visibleRows: [RuleRow] {
        let needle = filterText.trimmingCharacters(in: .whitespaces).lowercased()
        return rules.breakpointRules.enumerated().compactMap { index, rule in
            guard !needle.isEmpty
                ? rule.url.lowercased().contains(needle)
                    || rule.name.lowercased().contains(needle)
                : true
            else { return nil }
            return RuleRow(rule: rule, order: index + 1)
        }
    }

    private var rulesContent: some View {
        VStack(spacing: 0) {
            filterBar
            ruleTable
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
            TextField("breakpoint.filterPlaceholder", text: $filterText)
                .textFieldStyle(.roundedBorder)
            if !filterText.isEmpty {
                Button { filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L10n.format("breakpoint.count", visibleRows.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var ruleTable: some View {
        Table(visibleRows, selection: $ruleSelection) {
            TableColumn("breakpoint.order") { row in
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
            TableColumn("breakpoint.matchStyleColumn") { row in
                Text(row.rule.matchStyle.displayName)
                    .lineLimit(1)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(110)
            TableColumn("breakpoint.matchingURLs") { row in
                Text(row.rule.url)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(row.rule.url)
                    .foregroundStyle(row.rule.isEnabled ? .primary : .secondary)
            }
            .width(min: 160, ideal: 280)
            TableColumn("breakpoint.phases") { row in
                Text(verbatim: row.rule.phaseSummary)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 140)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button("common.edit") { editSelection(ids) }.disabled(ids.count != 1)
            Button("common.duplicate") { duplicate(ids) }.disabled(ids.isEmpty)
            Button("breakpoint.enableRule") { setEnabled(ids, enabled: true) }.disabled(ids.isEmpty)
            Button("breakpoint.disableRule") { setEnabled(ids, enabled: false) }.disabled(ids.isEmpty)
            Divider()
            Button("common.delete", role: .destructive) { delete(ids) }.disabled(ids.isEmpty)
        } primaryAction: { ids in
            editSelection(ids)
        }
        .onDeleteCommand { delete(ruleSelection) }
        .overlay {
            if visibleRows.isEmpty { emptyRulesState }
        }
    }

    private var emptyRulesState: some View {
        VStack(spacing: 12) {
            Text(rules.breakpointRules.isEmpty ? "breakpoint.empty" : "breakpoint.noMatches")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if rules.breakpointRules.isEmpty {
                Button("breakpoint.newRule", action: newRule)
            } else {
                Button("breakpoint.clearFilters") { filterText = "" }
            }
        }
        .padding(24)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if activeTab == .rules {
                Button { editSelection(ruleSelection) } label: { Label("common.edit", systemImage: "pencil") }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(ruleSelection.count != 1)
                Button { duplicate(ruleSelection) } label: { Label("common.duplicate", systemImage: "plus.square.on.square") }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(ruleSelection.isEmpty)
                Button { delete(ruleSelection) } label: { Label("common.delete", systemImage: "trash") }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(ruleSelection.isEmpty)

                Menu("breakpoint.reorder") {
                    Button("breakpoint.moveUp") { move(ruleSelection, by: -1) }.disabled(ruleSelection.count != 1)
                    Button("breakpoint.moveDown") { move(ruleSelection, by: 1) }.disabled(ruleSelection.count != 1)
                }
            }

            Spacer()

            Text("breakpoint.help")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Spacer()

            Button("common.done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Rule Actions

    private func newRule() {
        editingRule = EditorTarget(rule: BreakpointRule(), isNew: true)
    }

    private func editSelection(_ ids: Set<UUID>) {
        guard ids.count == 1, let rule = rules.breakpointRules.first(where: { ids.contains($0.id) }) else { return }
        editingRule = EditorTarget(rule: rule, isNew: false)
    }

    private func duplicate(_ ids: Set<UUID>) {
        for id in ids { rules.duplicateBreakpointRule(id: id) }
        if !ids.isEmpty { onApply() }
    }

    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        rules.removeBreakpointRules(ids: ids)
        ruleSelection.subtract(ids)
        onApply()
    }

    private func setEnabled(_ ids: Set<UUID>, enabled: Bool) {
        for id in ids { rules.setBreakpointRule(id: id, enabled: enabled) }
        onApply()
    }

    private func move(_ ids: Set<UUID>, by offset: Int) {
        guard ids.count == 1, let id = ids.first else { return }
        rules.moveBreakpointRule(id: id, by: offset)
        onApply()
    }
}

/// Interactive editor for one paused exchange.
private struct BreakpointPauseDetailView: View {
    private enum RequestActionMode: String, CaseIterable, Identifiable {
        case forward
        case mock
        var id: String { rawValue }
    }

    @EnvironmentObject var model: AppModel
    let pause: BreakpointPauseSnapshot

    @State private var requestMode: RequestActionMode = .forward
    @State private var method: String
    @State private var urlText: String
    @State private var requestHeaders: [Header]
    @State private var requestBodyText: String
    @State private var requestBodyIsEditable: Bool

    @State private var statusCodeText: String
    @State private var responseHeaders: [Header]
    @State private var responseBodyText: String
    @State private var responseBodyIsEditable: Bool

    @State private var validationMessage: String?

    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    private static let statusPresets = [200, 201, 204, 400, 401, 403, 404, 500, 502]

    init(pause: BreakpointPauseSnapshot) {
        self.pause = pause
        _method = State(initialValue: pause.request.method)
        _urlText = State(initialValue: pause.request.urlString)
        _requestHeaders = State(initialValue: pause.request.headers.entries)

        if let text = String(data: pause.request.body, encoding: .utf8) {
            _requestBodyText = State(initialValue: text)
            _requestBodyIsEditable = State(initialValue: true)
        } else {
            _requestBodyText = State(initialValue: "[\(pause.request.body.count) bytes of binary payload]")
            _requestBodyIsEditable = State(initialValue: false)
        }

        let initialResponse = pause.response ?? HTTPResponse(
            statusCode: 200,
            headers: FlowKit.HTTPHeaders([Header(name: "Content-Type", value: "application/json")]),
            body: Data()
        )
        _statusCodeText = State(initialValue: "\(initialResponse.statusCode)")
        _responseHeaders = State(initialValue: initialResponse.headers.entries)
        let decoded = initialResponse.decodedBody
        if let text = String(data: decoded, encoding: .utf8) {
            _responseBodyText = State(initialValue: text)
            _responseBodyIsEditable = State(initialValue: true)
        } else {
            _responseBodyText = State(initialValue: "[\(decoded.count) bytes of binary payload]")
            _responseBodyIsEditable = State(initialValue: false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch pause.phase {
                    case .request:
                        requestEditor
                    case .response:
                        responseEditor
                    case .tunnel:
                        tunnelSummary
                    }
                }
                .padding(16)
            }
            Divider()
            actionBar
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Text(pause.phase.displayName)
                .font(.headline)
            Text("•").foregroundStyle(.tertiary)
            Text(pause.ruleName)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            if pause.phase == .request {
                Picker("", selection: $requestMode) {
                    Text("breakpoint.held.forwardRequest").tag(RequestActionMode.forward)
                    Text("breakpoint.held.mockResponse").tag(RequestActionMode.mock)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var requestEditor: some View {
        if requestMode == .forward {
            HStack(spacing: 8) {
                Picker("", selection: $method) {
                    ForEach(Self.methods, id: \.self) { Text($0).tag($0) }
                    if !Self.methods.contains(method) {
                        Text(method).tag(method)
                    }
                }
                .labelsHidden()
                .frame(width: 100)

                TextField("compose.urlPlaceholder", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
            }

            HeaderEditorView(headers: $requestHeaders)

            VStack(alignment: .leading, spacing: 6) {
                Text("common.body").font(.headline)
                MockResponseTextView(
                    text: $requestBodyText,
                    isEditable: requestBodyIsEditable,
                    findJump: nil,
                    issue: nil
                )
                .frame(minHeight: 200)
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
            }
        } else {
            responseFields
        }
    }

    private var responseEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(pause.request.method) \(pause.request.urlString)")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)

            responseFields
        }
    }

    private var responseFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("breakpoint.held.statusCode").font(.headline)
                TextField("200", text: $statusCodeText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 80)
                if let code = Int(statusCodeText) {
                    Text(HTTPStatusText.text(for: code))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Menu("breakpoint.held.presets") {
                    ForEach(Self.statusPresets, id: \.self) { code in
                        Button("\(code) \(HTTPStatusText.text(for: code))") {
                            statusCodeText = "\(code)"
                        }
                    }
                }
                .fixedSize()
                Spacer()
            }

            HeaderEditorView(headers: $responseHeaders)

            VStack(alignment: .leading, spacing: 6) {
                Text("common.body").font(.headline)
                MockResponseTextView(
                    text: $responseBodyText,
                    isEditable: responseBodyIsEditable,
                    findJump: nil,
                    issue: nil
                )
                .frame(minHeight: 200)
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )
            }
        }
    }

    private var tunnelSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(pause.request.method) \(pause.request.host):\(pause.request.port)")
                .font(.system(.title3, design: .monospaced))
                .textSelection(.enabled)
            Text("breakpoint.held.tunnelHelp")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Spacer()
            Button("breakpoint.held.abort", role: .destructive) {
                model.abortBreakpoint(id: pause.id)
            }
            Button(executeButtonTitle) {
                execute()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var executeButtonTitle: LocalizedStringKey {
        switch pause.phase {
        case .request:
            return requestMode == .mock ? "breakpoint.held.sendResponse" : "breakpoint.held.execute"
        case .response:
            return "breakpoint.held.execute"
        case .tunnel:
            return "breakpoint.held.resumeTunnel"
        }
    }

    private func execute() {
        validationMessage = nil
        switch pause.phase {
        case .request where requestMode == .forward:
            guard let components = URLComponents(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = components.scheme?.lowercased(),
                  let host = components.host, !host.isEmpty
            else {
                validationMessage = L10n.string("breakpoint.held.invalidURL")
                return
            }
            let port = components.port ?? (scheme == "https" ? 443 : 80)
            var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery, !query.isEmpty {
                path += "?\(query)"
            }
            let body = requestBodyIsEditable ? Data(requestBodyText.utf8) : pause.request.body
            let edited = HTTPRequest(
                method: method,
                scheme: scheme,
                host: host,
                port: port,
                path: path,
                httpVersion: pause.request.httpVersion,
                headers: FlowKit.HTTPHeaders(requestHeaders),
                body: body
            )
            model.resumeBreakpoint(id: pause.id, editedRequest: edited)

        case .request where requestMode == .mock:
            guard let response = buildEditedResponse(original: nil) else { return }
            model.respondBreakpoint(id: pause.id, with: response)

        case .response:
            guard let response = buildEditedResponse(original: pause.response) else { return }
            model.resumeBreakpoint(id: pause.id, editedResponse: response)

        default:
            model.resumeBreakpoint(id: pause.id)
        }
    }

    private func buildEditedResponse(original: HTTPResponse?) -> HTTPResponse? {
        guard let status = Int(statusCodeText.trimmingCharacters(in: .whitespaces)),
              (100...599).contains(status) else {
            validationMessage = L10n.string("breakpoint.held.invalidStatus")
            return nil
        }
        var headers = FlowKit.HTTPHeaders(responseHeaders)
        let body: Data
        if responseBodyIsEditable {
            // Re-encoded as plain UTF-8 text; drop stale Content-Encoding so clients do not
            // try to gunzip/brotli-decode plain bytes.
            headers.remove(name: "Content-Encoding")
            body = Data(responseBodyText.utf8)
        } else {
            body = original?.body ?? Data()
        }
        return HTTPResponse(
            statusCode: status,
            httpVersion: original?.httpVersion ?? "HTTP/1.1",
            headers: headers,
            body: body
        )
    }
}

/// Create or edit one Breakpoint rule.
struct BreakpointEditorView: View {
    let rule: BreakpointRule
    let isNew: Bool
    var onSave: (BreakpointRule) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: BreakpointRule
    @State private var validationMessage: String?

    private static let methods = ["", "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT"]

    init(rule: BreakpointRule, isNew: Bool, onSave: @escaping (BreakpointRule) -> Void) {
        self.rule = rule
        self.isNew = isNew
        self.onSave = onSave
        _draft = State(initialValue: rule)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "breakpoint.newRuleTitle" : "breakpoint.editRuleTitle")
                .font(.title3).bold()
                .padding([.horizontal, .top], 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    matchingCard
                    phasesCard
                }
                .padding(18)
            }

            Divider()
            footer
        }
        .frame(width: 560, height: 460)
    }

    private var matchingCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                labeledField("common.name") {
                    TextField("breakpoint.namePlaceholder", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("breakpoint.url") {
                    TextField("breakpoint.urlPlaceholder", text: $draft.url)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                }
                HStack(spacing: 16) {
                    labeledField("breakpoint.matchStyle") {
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
                Toggle("breakpoint.includeSubpaths", isOn: $draft.includePath)
                Text(draft.matchStyle.help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var phasesCard: some View {
        GroupBox("breakpoint.phases") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("breakpoint.breakOnRequest", isOn: $draft.breakOnRequest)
                Toggle("breakpoint.breakOnResponse", isOn: $draft.breakOnResponse)
                Toggle("breakpoint.ruleEnabled", isOn: $draft.isEnabled)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        guard !draft.url.isEmpty else {
            validationMessage = L10n.string("breakpoint.urlRequired")
            return
        }
        guard draft.breakOnRequest || draft.breakOnResponse else {
            validationMessage = L10n.string("breakpoint.phaseRequired")
            return
        }
        onSave(draft)
        dismiss()
    }
}
