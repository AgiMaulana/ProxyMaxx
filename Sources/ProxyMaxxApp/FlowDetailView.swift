import SwiftUI
import FlowKit
import RuleKit
import CodeGenKit

/// Which half of the transaction the inspector shows.
private enum Side: CaseIterable {
    case request
    case response

    var title: LocalizedStringKey {
        switch self {
        case .request: return "common.request"
        case .response: return "common.response"
        }
    }
}

/// How the body payload is rendered.
private enum BodyMode: CaseIterable {
    case pretty
    case raw
    case hex

    var title: LocalizedStringKey {
        switch self {
        case .pretty: return "common.pretty"
        case .raw: return "common.raw"
        case .hex: return "common.hex"
        }
    }

    /// The shared renderer's mode, so the inspector and the diff view cannot drift
    /// apart on how a body is presented.
    var renderMode: BodyRenderMode {
        switch self {
        case .pretty: return .pretty
        case .raw: return .raw
        case .hex: return .hex
        }
    }
}

/// Request/response inspector for a single captured flow.
struct FlowDetailView: View {
    static let maxFormattedPreviewBytes = 2 * 1024 * 1024 // 2 MiB
    static let maxHexPreviewBytes = 256 * 1024 // 256 KiB

    @EnvironmentObject var model: AppModel
    let flow: Flow
    @State private var side: Side = .response
    @State private var bodyMode: BodyMode = .pretty
    /// Drives the brief "Copied" state so the button confirms the pasteboard write.
    @State private var didCopyCurl = false

    // Push-frame controls for a flow that upgraded to WebSocket.
    @State private var wsPushDirection: WebSocketMessage.Direction = .serverToClient
    @State private var wsPushOpcode = "text"
    @State private var wsPushBody = ""
    @State private var wsPushStatus: String?
    @State private var wsPushFailed = false

    // Find in the visible request/response body (⌘F, right-click → Find).
    @State private var showFind = false
    @State private var findQuery = ""
    @State private var findMatchIndex = 0
    @State private var findJump: FindMatchJump?
    @FocusState private var findFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Picker("", selection: $side) {
                ForEach(Side.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            if showFind {
                FindBarView(
                    query: $findQuery,
                    matchIndex: findMatchIndex,
                    matchCount: findMatches.count,
                    isFocused: $findFieldFocused,
                    onPrevious: { selectFindMatch(findMatchIndex - 1) },
                    onNext: { selectFindMatch(findMatchIndex + 1) },
                    onClose: closeFind
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    clientSection
                    if side == .request { requestSection } else { responseSection }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background {
            // ⌘F opens the bar from anywhere in the pane, matching the mock response editor.
            Button("") { openFind() }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
        }
        .onChange(of: findQuery) { _, _ in selectFindMatch(0) }
        .onChange(of: side) { _, _ in selectFindMatch(0) }
        .onChange(of: bodyMode) { _, _ in selectFindMatch(0) }
        .contextMenu {
            Button("common.find") { openFind() }
            Divider()
            Button("main.mapResponse") {
                model.mapFlowToMapLocal(flow)
            }
            Button("breakpoint.addForFlow") {
                model.addBreakpointForFlow(flow)
            }
            Divider()
            Button("main.copyURL") { Self.copyToPasteboard(flow.url) }
            Menu("main.export") {
                Button("main.exportCurl") { Self.copyToPasteboard(flow.curlCommand) }
            }
        }
    }

    private static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(flow.method)
                    .font(.system(.body, design: .monospaced))
                    .fontWeight(.bold)
                    .foregroundStyle(MainView.methodColor(flow.method))
                if let status = flow.statusCode {
                    Text(verbatim: "\(status)")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(MainView.statusColor(status))
                    Text(HTTPStatusText.text(for: status)).font(.callout).foregroundStyle(.secondary)
                }
                if flow.isIntercepted {
                    Label("inspector.decrypted", systemImage: "lock.open")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if flow.request.isHTTPS {
                    Label("inspector.tunneled", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if flow.isMappedLocally {
                    Label("common.mapLocal", systemImage: "doc.text")
                        .font(.caption)
                        .foregroundStyle(.blue)
                        .help(flow.localMapSource ?? "")
                }
                if flow.isScripted {
                    Label("common.scripting", systemImage: "curlybraces")
                        .font(.caption)
                        .foregroundStyle(.purple)
                        .help(flow.scriptedBy ?? "")
                }
                if flow.isBreakpointed {
                    Label("common.breakpoint", systemImage: "pause.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .help(flow.breakpointedBy ?? "")
                }
                if flow.isStreamingResponse == true {
                    Label("inspector.streaming", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                exportMenu
            }
            Text(flow.url)
                .font(.callout)
                .textSelection(.enabled)
                .lineLimit(3)
            HStack(spacing: 14) {
                Text(L10n.format("inspector.metric", L10n.string("common.timestamp"), TimeFormatting.humanReadable(flow.timing.start)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                metric(L10n.string("common.total"), flow.timing.total)
                metric(L10n.string("common.latency"), flow.timing.latency)
                if let client = flow.clientAddress { Text(client).font(.caption).foregroundStyle(.tertiary) }
            }
        }
        .padding(12)
    }

    /// The context menu already offers this, but a menu nobody opens hides the feature.
    /// The button sits in the header so it is visible as soon as a flow is selected.
    private var exportMenu: some View {
        Menu {
            Button(didCopyCurl ? L10n.string("common.copied") : L10n.string("main.exportCurl")) {
                Self.copyToPasteboard(flow.curlCommand)
                didCopyCurl = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    didCopyCurl = false
                }
            }
        } label: {
            Label(L10n.string("main.export"), systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .controlSize(.small)
        .help("inspector.copyCurlHelp")
    }

    @ViewBuilder
    private func metric(_ title: String, _ value: TimeInterval?) -> some View {
        if let value {
            let formatted = value < 1
                ? String(format: "%.0f ms", value * 1000)
                : String(format: "%.2f s", value)
            Text(L10n.format("inspector.metric", title, formatted))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Sections

    private var clientSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("common.client")
            if let device = flow.connectedDevice {
                Label(device.name, systemImage: device.symbolName)
                    .font(.callout)
                    .textSelection(.enabled)
                keyValueTable([("client.deviceSerial", device.serial), ("client.address", device.address)])
            } else if let app = flow.clientApp {
                ClientAppLabel(app: app)
                    .font(.callout)
                    .textSelection(.enabled)
                keyValueTable(clientMetadata(for: app))
            } else if flow.origin == .remoteDevice {
                Text("client.remoteDevice").font(.callout)
                Text("client.remoteDeviceUnattributed").font(.caption).foregroundStyle(.secondary)
                if let address = flow.clientAddress {
                    keyValueTable([("client.address", address)])
                }
            } else {
                Text("client.unknown")
                    .font(.callout)
                Text("client.unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let address = flow.clientAddress {
                    keyValueTable([("client.address", address)])
                }
            }
        }
    }

    private func clientMetadata(for app: ClientApp) -> [(LocalizedStringKey, String)] {
        var fields: [(LocalizedStringKey, String)] = []
        if let bundleIdentifier = app.bundleIdentifier {
            fields.append(("client.bundleIdentifier", bundleIdentifier))
        }
        if let pid = app.pid { fields.append(("client.pid", String(pid))) }
        if let path = app.path { fields.append(("common.path", path)) }
        return fields
    }

    /// The general rows for the request section. The tunnel the flow rode on is named
    /// when it rode a decoded h2 connection (#96); HTTP/1.1 traffic has no connection
    /// number, so no row appears for it.
    private var requestGeneralRows: [(LocalizedStringKey, String)] {
        var rows: [(LocalizedStringKey, String)] = [
            ("common.method", flow.request.method),
            ("common.url", flow.request.urlString),
            ("common.version", flow.request.httpVersion),
        ]
        if let connectionID = flow.connectionID {
            rows.append(("main.connection", "#\(connectionID)"))
        }
        return rows
    }

    private var requestSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("common.general")
            keyValueTable(requestGeneralRows)
            headersSection("inspector.requestHeaders", flow.request.headers)
            bodySection("inspector.requestBody", data: flow.request.body, contentType: flow.request.contentType, encoding: flow.request.contentEncoding, isTruncated: flow.isRequestBodyTruncated, isRequest: true)
        }
    }

    private var responseSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = flow.error, flow.response == nil {
                sectionTitle("common.error")
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if let response = flow.response {
                sectionTitle("common.general")
                keyValueTable([
                    ("common.status", "\(response.statusCode) \(response.statusText)"),
                    ("common.version", response.httpVersion),
                    ("inspector.contentType", response.headers["Content-Type"] ?? "—"),
                    ("inspector.contentLength", response.headers["Content-Length"] ?? "\(response.body.count)"),
                ])
                if let source = flow.localMapSource {
                    keyValueTable([("inspector.mappedFrom", source)])
                }
                if let rule = flow.blockedBy {
                    keyValueTable([("inspector.blockedBy", rule)])
                }
                if let rule = flow.remappedBy {
                    keyValueTable([("inspector.remappedBy", rule)])
                }
                if let target = flow.remappedTo {
                    keyValueTable([("inspector.remappedTo", target)])
                }
                if let rule = flow.dnsSpoofedBy {
                    keyValueTable([("inspector.dnsSpoofedBy", rule)])
                }
                if let target = flow.dnsSpoofedTo {
                    keyValueTable([("inspector.dnsSpoofedTo", target)])
                }
                if let inlet = flow.inletSource {
                    keyValueTable([("inspector.viaInlet", inlet)])
                }
                if let identity = flow.inletClientIdentity {
                    keyValueTable([("inspector.inletClientIdentity", identity)])
                }
                if let rule = flow.scriptedBy {
                    keyValueTable([("inspector.scriptedBy", rule)])
                }
                if let rule = flow.breakpointedBy {
                    keyValueTable([("inspector.breakpointedBy", rule)])
                }
                headersSection("inspector.responseHeaders", response.headers)
                bodySection(
                    "inspector.responseBody",
                    data: response.body,
                    contentType: response.contentType,
                    encoding: response.contentEncoding,
                    isTruncated: flow.isResponseBodyTruncated,
                    isStreaming: flow.isStreamingResponse == true,
                    isRequest: false
                )
                if let messages = flow.webSocketMessages, !messages.isEmpty {
                    webSocketSection(messages)
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("inspector.waiting").foregroundStyle(.secondary) }
            }
        }
    }

    private func sectionTitle(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.headline)
    }

    private func keyValueTable(_ pairs: [(LocalizedStringKey, String)]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(pairs.indices, id: \.self) { index in
                let pair = pairs[index]
                HStack(alignment: .top, spacing: 8) {
                    Text(pair.0)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 110, alignment: .leading)
                    Text(pair.1)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// Frames that crossed a connection after its `101` upgrade, oldest first.
    private func webSocketSection(_ messages: [WebSocketMessage]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                sectionTitle("inspector.webSocketFrames")
                Text(verbatim: "\(messages.count)").font(.caption).foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                    HStack(alignment: .top, spacing: 8) {
                        Text(message.direction == .clientToServer ? "→" : "←")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(message.direction == .clientToServer ? Color.blue : Color.green)
                        Text(message.opcode)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 76, alignment: .leading)
                        Text(Self.preview(of: message))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if message.isInjected == true {
                            Text("inspector.wsInjected")
                                .font(.system(.caption2, design: .rounded).weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                        if message.isDropped == true {
                            Text("inspector.wsDropped")
                                .font(.system(.caption2, design: .rounded).weight(.semibold))
                                .foregroundStyle(.red)
                        }
                        if let scriptedBy = message.scriptedBy {
                            Text(L10n.format("inspector.wsScriptedBy", scriptedBy))
                                .font(.system(.caption2, design: .rounded).weight(.semibold))
                                .foregroundStyle(.purple)
                        }
                    }
                }
            }
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            webSocketPushControls
        }
    }

    /// Write a frame the origin never sent. The origin does not have to cooperate: the
    /// relay frames and masks the push, and records it on this flow as injected.
    private var webSocketPushControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Picker(selection: $wsPushDirection) {
                    Text("inspector.wsPushToClient").tag(WebSocketMessage.Direction.serverToClient)
                    Text("inspector.wsPushToOrigin").tag(WebSocketMessage.Direction.clientToServer)
                } label: {
                    EmptyView()
                }
                .labelsHidden()
                .frame(width: 130)

                Picker(selection: $wsPushOpcode) {
                    Text(verbatim: "text").tag("text")
                    Text(verbatim: "binary").tag("binary")
                    Text(verbatim: "ping").tag("ping")
                    Text(verbatim: "pong").tag("pong")
                } label: {
                    EmptyView()
                }
                .labelsHidden()
                .frame(width: 90)

                TextField("inspector.wsPushPlaceholder", text: $wsPushBody)
                    .textFieldStyle(.roundedBorder)

                Button("inspector.wsPush") {
                    pushWebSocketFrame()
                }
                .disabled(wsPushBody.isEmpty)
            }
            if let wsPushStatus {
                Text(wsPushStatus)
                    .font(.caption)
                    .foregroundStyle(wsPushFailed ? Color.orange : Color.secondary)
            }
        }
        .padding(.top, 2)
    }

    private func pushWebSocketFrame() {
        let payload = Data(wsPushBody.utf8)
        let error = model.pushWebSocketFrame(
            flowID: flow.id,
            direction: wsPushDirection,
            opcode: wsPushOpcode,
            payload: payload
        )
        wsPushFailed = error != nil
        wsPushStatus = error ?? String(
            format: L10n.string("inspector.wsPushed"),
            wsPushOpcode,
            payload.count
        )
    }

    /// Text frames read as text; everything else keeps a short hex hint, which is
    /// enough to recognise a payload without decoding a binary protocol.
    private static func preview(of message: WebSocketMessage) -> String {
        let textOpcode = message.opcode == "text"
            || message.opcode == "continuation"
            || message.opcode == "close"
        if textOpcode, let text = String(data: message.payload, encoding: .utf8), !text.isEmpty {
            return text
        }
        if message.payload.isEmpty {
            return L10n.string("inspector.empty")
        }
        let prefix = message.payload.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
        let hint = message.payload.count > 32 ? prefix + " …" : prefix
        return L10n.format("inspector.bodySize", message.payload.count, hint)
    }

    private func headersSection(_ title: LocalizedStringKey, _ headers: HTTPHeaders) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(title)
            if headers.isEmpty {
                Text("common.none").font(.caption).foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(headers.entries.enumerated()), id: \.offset) { _, header in
                        HStack(alignment: .top, spacing: 8) {
                            Text(header.name)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.blue)
                                .frame(width: 160, alignment: .leading)
                            Text(header.value)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func bodySection(
        _ title: LocalizedStringKey,
        data: Data,
        contentType: MIMEType?,
        encoding: String? = nil,
        isTruncated: Bool = false,
        isStreaming: Bool = false,
        isRequest: Bool = false
    ) -> some View {
        // Decode once per flow revision and cache the result, so every mode below
        // (preview, pretty, raw, hex) sees the payload without re-decompressing on every redraw.
        let decoded = DecodedBodyCache.shared.decoded(
            data: data,
            encoding: encoding,
            flowID: flow.id,
            revision: flow.revision ?? 0,
            isRequest: isRequest
        )
        let displayData = decoded ?? data
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(title)
                Spacer()
                if isStreaming {
                    Label("inspector.streaming", systemImage: "dot.radiowaves.left.and.right")
                        .font(.caption).foregroundStyle(.orange)
                }
                if isTruncated {
                    Label("inspector.truncated", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .help("inspector.truncatedHelp")
                }
                if decoded != nil, let encoding {
                    Text(L10n.format("inspector.decoded", encoding))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let declared = ProtobufResolver(rules: model.ruleStore.protobufRules)
                    .declaredMessageType(for: flow, isRequest: isRequest) {
                    // Named by a rule or the content type. When no schema defines it the
                    // body still renders, by field number — say why.
                    if model.ruleStore.isProtobufEnabled,
                       ProtobufResolver(rules: model.ruleStore.protobufRules)
                           .isSchemaMissing(for: flow, isRequest: isRequest) {
                        Label("inspector.schemaMissing", systemImage: "questionmark.circle")
                            .font(.caption).foregroundStyle(.orange)
                            .help("inspector.schemaMissingHelp")
                    } else {
                        Text(declared)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(BodyFormatting.byteCount(displayData.count))
                    .font(.caption).foregroundStyle(.secondary)
                Picker("", selection: $bodyMode) {
                    ForEach(BodyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 190)
            }
            BodyPayloadView(
                data: displayData,
                contentType: contentType,
                mode: bodyMode,
                version: flow.revision ?? 0,
                protobuf: protobufContext(isRequest: isRequest),
                findJump: findJump,
                onFind: openFind
            )
            .equatable()
        }
    }

    // MARK: - Find in the visible body

    private func openFind() {
        showFind = true
        DispatchQueue.main.async { findFieldFocused = true }
        selectFindMatch(0)
    }

    private func closeFind() {
        showFind = false
        findFieldFocused = false
    }

    /// Case-insensitive matches over the body text exactly as the inspector renders it
    /// (current side, decode, and Pretty/Raw/Hex mode). Images have no text to search.
    private var findMatches: [NSRange] {
        guard showFind, !findQuery.isEmpty, let text = activeBodyText else { return [] }
        return FindMatches.ranges(in: text, query: findQuery)
    }

    private func selectFindMatch(_ index: Int) {
        let matches = findMatches
        guard !matches.isEmpty else {
            findJump = nil
            return
        }
        let wrapped = ((index % matches.count) + matches.count) % matches.count
        findMatchIndex = wrapped
        findJump = FindMatchJump(range: matches[wrapped])
    }

    /// The schema and message type a rule or the content type resolved for one side.
    private func protobufContext(isRequest: Bool) -> ProtobufDecodeContext? {
        guard model.ruleStore.isProtobufEnabled else { return nil }
        return ProtobufResolver(rules: model.ruleStore.protobufRules)
            .context(for: flow, isRequest: isRequest)
    }

    private var activeBodyPayload: (data: Data, contentType: MIMEType?, encoding: String?, isRequest: Bool)? {
        switch side {
        case .request:
            return (flow.request.body, flow.request.contentType, flow.request.contentEncoding, true)
        case .response:
            guard let response = flow.response else { return nil }
            return (response.body, response.contentType, response.contentEncoding, false)
        }
    }

    private var activeBodyText: String? {
        guard let payload = activeBodyPayload else { return nil }
        let decoded = DecodedBodyCache.shared.decoded(
            data: payload.data,
            encoding: payload.encoding,
            flowID: flow.id,
            revision: flow.revision ?? 0,
            isRequest: payload.isRequest
        )
        let displayData = decoded ?? payload.data
        if payload.contentType?.isImage == true, NSImage(data: displayData) != nil { return nil }
        return BodyPayloadView.renderedText(
            data: displayData,
            contentType: payload.contentType,
            mode: bodyMode,
            protobuf: protobufContext(isRequest: payload.isRequest)
        )
    }
}

/// Renders a body payload: an image preview, pretty/raw text, or a hex dump.
///
/// `Equatable` so SwiftUI skips the decode and format work when the inspector is
/// redrawn with an unchanged body. The traffic list redraws up to ten times a second
/// while capture runs, so equality avoids full-buffer byte scans by comparing the
/// flow revision, byte count, and a preview slice.
private struct BodyPayloadView: View, Equatable {
    let data: Data
    let contentType: MIMEType?
    let mode: BodyMode
    var version: Int = 0
    /// Schema and message type for a protobuf body, resolved by the inspector.
    var protobuf: ProtobufDecodeContext?
    var findJump: FindMatchJump?
    var onFind: () -> Void = {}

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.mode == rhs.mode,
              lhs.contentType == rhs.contentType,
              lhs.version == rhs.version,
              lhs.findJump == rhs.findJump,
              lhs.data.count == rhs.data.count else {
            return false
        }
        guard lhs.data.count > 0 else { return true }
        // Fast comparison of preview slice (up to 512 bytes) rather than comparing entire large buffers
        let sliceLength = min(lhs.data.count, 512)
        return lhs.data.prefix(sliceLength) == rhs.data.prefix(sliceLength)
    }

    private var previewLimit: Int {
        mode == .hex ? FlowDetailView.maxHexPreviewBytes : FlowDetailView.maxFormattedPreviewBytes
    }

    private var isPreviewTruncated: Bool {
        data.count > previewLimit
    }

    var body: some View {
        if data.isEmpty {
            Text("common.empty").font(.caption).foregroundStyle(.tertiary)
        } else if let image = imagePreview() {
            image
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 260)
                .background(Color.black.opacity(0.05))
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if isPreviewTruncated {
                    HStack(spacing: 4) {
                        Image(systemName: "info.circle")
                        Text(L10n.format("inspector.previewTruncated", BodyFormatting.byteCount(previewLimit)))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                FindableTextView(text: renderedBody, jump: findJump, onFind: onFind)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func imagePreview() -> Image? {
        guard contentType?.isImage == true, let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
    }

    private var renderedBody: String {
        Self.renderedText(data: data, contentType: contentType, mode: mode, protobuf: protobuf)
    }

    /// The body string exactly as the inspector shows it, truncation included.
    /// The find bar matches against this same text, so counters and jumps agree.
    static func renderedText(
        data: Data,
        contentType: MIMEType?,
        mode: BodyMode,
        protobuf: ProtobufDecodeContext? = nil
    ) -> String {
        let limit = mode == .hex ? FlowDetailView.maxHexPreviewBytes : FlowDetailView.maxFormattedPreviewBytes
        return BodyFormatting.rendered(
            data: data,
            contentType: contentType,
            mode: mode.renderMode,
            limit: limit,
            protobuf: protobuf
        )
    }
}
