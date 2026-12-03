import SwiftUI
import AppKit
import UniformTypeIdentifiers
import RuleKit

struct InletImportPreview: Identifiable {
    let id = UUID()
    let source: String
    let entries: [Entry]

    struct Entry: Identifiable {
        let rule: InletRule
        let portConflict: Bool
        var id: UUID { rule.id }
    }
}

/// The file picker and parse step between "Import from …" and the preview sheet.
enum InletImportChooser {
    enum Source {
        case proxyman, charles

        fileprivate var title: String {
            L10n.string(self == .proxyman ? "inlet.importProxyman" : "inlet.importCharles")
        }
        fileprivate var contentType: UTType { self == .proxyman ? .json : .xml }
        fileprivate func parse(_ data: Data) throws -> [InletRule] {
            switch self {
            case .proxyman: return try InletImporter.parseProxyman(data)
            case .charles: return try InletImporter.parseCharles(data)
            }
        }
    }

    /// Parse `source` and hand back the preview. A parse failure reaches `failed`
    /// with the file name and the parser's reason.
    static func choose(
        _ source: Source,
        existing: [InletRule],
        preview: (InletImportPreview) -> Void,
        failed: (String) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [source.contentType]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = source.title
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let parsed = try source.parse(Data(contentsOf: url))
            let resolved = InletImporter.resolvingPortConflicts(in: parsed, against: existing)
            preview(InletImportPreview(source: source.title, entries: resolved.map {
                InletImportPreview.Entry(rule: $0.rule, portConflict: $0.portConflict)
            }))
        } catch {
            failed("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

struct InletImportPreviewView: View {
    let preview: InletImportPreview
    let onImport: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("inlet.importPreviewTitle").font(.title3).bold()
                Text(L10n.format("inlet.importPreviewCount", preview.entries.count, preview.source))
                    .font(.caption)
                Text("inlet.importPreviewHelp")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)

            Divider()
            Table(preview.entries) {
                TableColumn("common.name") { row in
                    Text(row.rule.displayName).lineLimit(1).help(row.rule.displayName)
                }
                .width(min: 120, ideal: 180)
                TableColumn("inlet.localPort") { row in
                    Group {
                        if row.portConflict {
                            Text("inlet.importAutomaticConflict")
                        } else if row.rule.localPort == 0 {
                            Text("inlet.automaticPort")
                        } else {
                            Text(verbatim: "\(row.rule.localPort)")
                        }
                    }
                    .font(.system(.caption, design: .monospaced))
                }
                .width(min: 120, ideal: 150)
                TableColumn("inlet.upstream") { row in
                    Text(row.rule.upstreamDescription)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.rule.upstreamDescription)
                }
                .width(min: 220, ideal: 360)
            }

            Divider()
            HStack {
                Spacer()
                Button("common.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("inlet.import") {
                    onImport()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 760, height: 480)
    }
}
