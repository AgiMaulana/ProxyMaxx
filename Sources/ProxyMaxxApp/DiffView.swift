import SwiftUI
import FlowKit
import RuleKit
import UniformTypeIdentifiers

/// The Diff window: two captures side by side.
///
/// Each side is either a flow from this session or an entry from a `.har` file. The
/// comparison itself is `FlowDiffEngine`, the same code `proxymaxx-cli flows diff`
/// runs, so the window and the shell agree line for line.
struct DiffView: View {
    /// The flows the table is currently showing, offered as "Choose flow…" candidates.
    let flows: [Flow]
    /// The flow the table handed over, when the window was opened from a row.
    let seed: Flow?

    @Environment(\.dismiss) private var dismiss

    @State private var left: Capture?
    @State private var right: Capture?
    @State private var part: Part = .response
    @State private var section: Section = .body
    @State private var picker: PickerTarget?
    @State private var importerTarget: Column?
    @State private var importError: String?

    /// One side of the comparison: the flow it compares and the label it shows.
    struct Capture: Identifiable {
        let id = UUID()
        let label: String
        let flow: Flow
    }

    /// Which of the two captures a control refers to.
    enum Column: String, Identifiable {
        case left
        case right

        var id: String { rawValue }
        var title: LocalizedStringKey { self == .left ? "diff.left" : "diff.right" }
    }

    /// Which half of each exchange is being compared.
    enum Part: CaseIterable {
        case request
        case response

        var title: LocalizedStringKey { self == .request ? "common.request" : "common.response" }
    }

    enum Section: CaseIterable {
        case headers
        case body

        var title: LocalizedStringKey { self == .headers ? "diff.headers" : "diff.body" }
    }

    struct PickerTarget: Identifiable {
        let id = UUID()
        let column: Column
    }

    init(flows: [Flow], seed: Flow?) {
        self.flows = flows
        self.seed = seed
        _left = State(initialValue: seed.map { Capture(label: FlowDiffEngine.label(for: $0), flow: $0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            sourceBar
            Divider()
            summaryBar
            Divider()
            sectionPicker
            Divider()
            content
        }
        .frame(minWidth: 860, idealWidth: 1080, maxWidth: 1200,
               minHeight: 560, idealHeight: 680, maxHeight: 900)
        .sheet(item: $picker) { target in
            FlowPickerView(flows: flows) { flow in
                set(flow: flow, on: target.column)
                picker = nil
            } onCancel: {
                picker = nil
            }
        }
        .fileImporter(
            isPresented: Binding(
                get: { importerTarget != nil },
                set: { if !$0 { importerTarget = nil } }
            ),
            allowedContentTypes: [.json, UTType(filenameExtension: "har") ?? .json],
            allowsMultipleSelection: false
        ) { result in
            guard let target = importerTarget else { return }
            importerTarget = nil
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                loadHAR(url, into: target)
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .alert("common.error", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("common.ok") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("diff.title").font(.title2).bold()
            Spacer()
            Button("common.done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var sourceBar: some View {
        HStack(spacing: 10) {
            columnMenu(.left, capture: left)
            Image(systemName: "arrow.left.arrow.right")
                .foregroundStyle(.secondary)
            columnMenu(.right, capture: right)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func columnMenu(_ column: Column, capture: Capture?) -> some View {
        Menu {
            if let seed, flows.contains(where: { $0.id == seed.id }) {
                Button("diff.useSelection") { set(flow: seed, on: column) }
            }
            if !flows.isEmpty {
                Button("diff.chooseFlow") { picker = .init(column: column) }
            }
            Button("diff.openHAR") { importerTarget = column }
        } label: {
            HStack(spacing: 6) {
                Text(column.title).font(.caption).foregroundStyle(.secondary)
                Text(capture?.label ?? L10n.string("diff.noneChosen"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var summaryBar: some View {
        if let comparison {
            HStack(spacing: 10) {
                Image(systemName: comparison.isIdentical ? "equal.circle.fill" : "arrow.triangle.swap")
                    .foregroundStyle(comparison.isIdentical ? .green : .orange)
                Text(comparison.isIdentical ? "diff.identical" : "diff.different")
                    .font(.callout)
                if comparison.statusChanged {
                    Text(verbatim: "\(comparison.leftStatus.map(String.init) ?? "-") → \(comparison.rightStatus.map(String.init) ?? "-")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let delta = comparison.response?.byteDelta, delta != 0 {
                    Text(verbatim: delta > 0 ? "+\(delta) B" : "\(delta) B")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        } else {
            HStack {
                Text("diff.chooseTwo")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private var sectionPicker: some View {
        HStack(spacing: 10) {
            Picker("", selection: $part) {
                ForEach(Part.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)

            Picker("", selection: $section) {
                ForEach(Section.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let comparison {
            if section == .headers {
                headerRows(comparison)
            } else {
                bodyRows(comparison)
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "square.split.2x1")
                    .font(.system(size: 34))
                    .foregroundStyle(.tertiary)
                Text("diff.chooseTwo").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func headerRows(_ comparison: FlowDiff) -> some View {
        let changes = message(in: comparison).headers
        return ScrollView {
            LazyVStack(spacing: 0) {
                if changes.isEmpty {
                    Text("diff.noHeaderChanges")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(16)
                } else {
                    ForEach(Array(changes.enumerated()), id: \.offset) { _, change in
                        DiffRow(
                            kind: change.isAddition ? .added : (change.isRemoval ? .removed : nil),
                            leftNumber: nil,
                            rightNumber: nil,
                            left: change.left,
                            right: change.right,
                            name: change.name,
                            mode: .headers
                        )
                        .equatable()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bodyRows(_ comparison: FlowDiff) -> some View {
        if case .text(let lines, let truncated) = message(in: comparison).body {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if truncated {
                        Text("diff.truncated")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        DiffRow(
                            kind: line.kind,
                            leftNumber: line.leftNumber,
                            rightNumber: line.rightNumber,
                            left: line.kind == .added ? nil : line.text,
                            right: line.kind == .removed ? nil : line.text,
                            name: nil,
                            mode: .body
                        )
                        .equatable()
                    }
                }
            }
        } else {
            VStack(spacing: 6) {
                Text(placeholder(for: message(in: comparison).body))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func message(in comparison: FlowDiff) -> MessageDiff {
        part == .request ? comparison.request : (comparison.response ?? comparison.request)
    }

    private func placeholder(for body: BodyDiff) -> LocalizedStringKey {
        switch body {
        case .binary: return "diff.binaryBody"
        case .onlyOneSide: return "diff.oneSideBody"
        case .unavailable: return "diff.noResponse"
        case .identical, .text: return "diff.identical"
        }
    }

    // MARK: - State

    /// The comparison, recomputed whenever either side changes.
    private var comparison: FlowDiff? {
        guard let left, let right else { return nil }
        return FlowDiffEngine.compare(left.flow, right.flow)
    }

    private func set(flow: Flow, on column: Column) {
        let capture = Capture(label: FlowDiffEngine.label(for: flow), flow: flow)
        if column == .left { left = capture } else { right = capture }
    }

    private func loadHAR(_ url: URL, into column: Column) {
        do {
            let data = try Data(contentsOf: url)
            let entries = try HARFlowBridge.flows(fromDocument: data)
            guard let first = entries.first else {
                importError = L10n.string("diff.harEmpty")
                return
            }
            // A single-entry archive names itself; a bigger one loads its first entry and
            // says which of how many, so the reader knows there are more to pick from.
            let summary = FlowDiffEngine.label(for: first)
            let label = entries.count > 1
                ? "\(url.lastPathComponent) [1/\(entries.count)] \(summary)"
                : "\(url.lastPathComponent) \(summary)"
            let capture = Capture(label: label, flow: first)
            if column == .left { left = capture } else { right = capture }
        } catch {
            importError = error.localizedDescription
        }
    }
}

/// Chooses one flow from the session for a side of the comparison.
private struct FlowPickerView: View {
    let flows: [Flow]
    var onPick: (Flow) -> Void
    var onCancel: () -> Void

    @State private var selection: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("diff.chooseFlowTitle").font(.title3).bold()
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            Table(flows, selection: $selection) {
                TableColumn("common.method") { flow in
                    Text(flow.method).font(.system(.caption, design: .monospaced))
                }
                .width(60)
                TableColumn("common.status") { flow in
                    Text(flow.statusCode.map(String.init) ?? "—")
                        .font(.system(.caption, design: .monospaced))
                }
                .width(56)
                TableColumn("common.host") { flow in Text(flow.host).lineLimit(1) }
                TableColumn("common.path") { flow in Text(flow.path).lineLimit(1).truncationMode(.middle) }
            }
            Divider()
            HStack {
                Spacer()
                Button("common.cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("common.done") {
                    if let selection, let flow = flows.first(where: { $0.id == selection }) {
                        onPick(flow)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
            .padding(12)
        }
        .frame(minWidth: 640, minHeight: 420)
    }
}

/// One aligned row: the left cell, the right cell, and a tinted background per kind.
private struct DiffRow: View, Equatable {
    enum Mode { case headers, body }

    let kind: DiffLineKind?
    let leftNumber: Int?
    let rightNumber: Int?
    let left: String?
    let right: String?
    /// The header name, shown in both cells of a header row.
    let name: String?
    let mode: Mode

    private static let gutterWidth: CGFloat = 44
    private static let nameWidth: CGFloat = 150

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            cell(text: left, number: leftNumber, tint: kind == .removed ? Color.red.opacity(0.14) : .clear)
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
            cell(text: right, number: rightNumber, tint: kind == .added ? Color.green.opacity(0.14) : .clear)
        }
    }

    private func cell(text: String?, number: Int?, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if mode == .body {
                Text(number.map(String.init) ?? "")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: Self.gutterWidth, alignment: .trailing)
            }
            if let name, mode == .headers {
                Text(name)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: Self.nameWidth, alignment: .leading)
            }
            Text(text ?? "")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(mode == .headers ? 3 : nil)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint)
    }
}
