import SwiftUI
import FlowKit

/// Editable header rows bound to `[Header]`: order and duplicates preserved, one row
/// deleted at a time, and a trailing control that appends an empty pair.
struct HeaderEditorView: View {
    @Binding var headers: [Header]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("compose.headers")
                .font(.headline)
            ForEach(Array(headers.indices), id: \.self) { index in
                HStack(spacing: 6) {
                    TextField("compose.headerName", text: $headers[index].name)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 190)
                    TextField("compose.headerValue", text: $headers[index].value)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                    Button {
                        headers.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("compose.removeHeaderHelp")
                }
            }
            Button("compose.addHeader") {
                headers.append(Header(name: "", value: ""))
            }
            .font(.caption)
        }
    }
}
