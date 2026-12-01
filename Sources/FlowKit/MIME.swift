import Foundation

/// A parsed `Content-Type` value: `type/subtype; param=value`.
public struct MIMEType: Codable, Hashable, Sendable {
    public let type: String
    public let subtype: String
    public let parameters: [String: String]

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let essence = parts.first, essence.contains("/") else { return nil }
        let components = essence.split(separator: "/", maxSplits: 1).map(String.init)
        guard components.count == 2 else { return nil }
        self.type = components[0].lowercased()
        self.subtype = components[1].lowercased()
        var params: [String: String] = [:]
        for part in parts.dropFirst() {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = part[part.startIndex..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            params[key] = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        self.parameters = params
    }

    public init(type: String, subtype: String, parameters: [String: String] = [:]) {
        self.type = type.lowercased()
        self.subtype = subtype.lowercased()
        self.parameters = parameters
    }

    public var essence: String { "\(type)/\(subtype)" }

    public var charset: String? { parameters["charset"] }

    /// Renderable as text. A protobuf or gRPC body is decoded to text by
    /// `BodyFormatting`, so it belongs here rather than in the binary path, and the diff
    /// view compares two of them line by line like any other text body.
    public var isText: Bool {
        type == "text" || isJSON || isProtobuf || isGRPC
            || subtype == "xml" || subtype == "javascript" || subtype == "x-www-form-urlencoded"
    }

    public var isJSON: Bool {
        subtype == "json" || subtype.hasSuffix("+json")
    }

    public var isXML: Bool {
        subtype == "xml" || subtype.hasSuffix("+xml") || subtype == "html" || subtype == "xhtml"
    }

    public var isHTML: Bool { subtype == "html" || subtype == "xhtml" }

    public var isImage: Bool { type == "image" }

    public var isForm: Bool { subtype == "x-www-form-urlencoded" }

    public var isMultipart: Bool { subtype.hasPrefix("multipart") }

    public var isJavaScript: Bool {
        subtype == "javascript" || subtype == "ecmascript" || subtype == "x-javascript"
    }

    public var isCSS: Bool { subtype == "css" }

    public var isBinary: Bool {
        !isText && !isImage && !isJSON && !isXML && !isForm && !isMultipart && !isJavaScript && !isCSS
    }

    /// `application/graphql` carries the bare document; a JSON envelope is recognised
    /// by its `query` key, not by the content type, so the header is not needed for it.
    public var isGraphQL: Bool {
        subtype == "graphql" || parameters["x-graphql"] != nil
    }

    /// Protobuf wire format, declared.
    public var isProtobuf: Bool {
        subtype == "protobuf" || subtype == "x-protobuf" || subtype.hasSuffix("+protobuf")
    }

    /// gRPC: `application/grpc`, with or without a `+proto`/`+json` suffix.
    public var isGRPC: Bool {
        type == "application" && subtype.hasPrefix("grpc")
    }

    /// gRPC-Web frames a trailer frame after the messages, marked by the high bit of its
    /// five-byte prefix; plain gRPC never sets it. The media type is
    /// `application/grpc-web`, optionally with a `+proto` or `+json` suffix.
    public var isGRPCWeb: Bool {
        isGRPC && (subtype.hasPrefix("grpc-web") || subtype.hasSuffix("+web"))
    }

    /// The message type a protobuf body declares, when it declares one.
    ///
    /// gRPC carries the body's message type in the content type rather than in the body,
    /// so a request may name it as `application/grpc+proto; messageType=demo.User`, or
    /// with the shorter `type=` some clients send. Nil means the body has to be read with
    /// a rule or not at all.
    public var protobufMessageType: String? {
        for key in ["messagetype", "message-type", "x-protobuf-message-type", "type"] {
            if let value = parameters[key], !value.isEmpty { return value }
        }
        return nil
    }

    /// Guess a content type from a file extension.
    ///
    /// Map Local serves an arbitrary file as a response body, and the client needs a
    /// content type to render it, so the extension is the only signal available.
    /// An unknown extension resolves to `application/octet-stream`, which is what the
    /// bytes honestly are when nothing identifies them.
    public static func inferred(forPathExtension pathExtension: String) -> MIMEType {
        let ext = pathExtension.lowercased()
        let essence: String
        switch ext {
        case "html", "htm": essence = "text/html"
        case "css": essence = "text/css"
        case "js", "mjs", "cjs": essence = "text/javascript"
        case "json", "map", "http": essence = "application/json"
        case "xml", "plist", "xhtml": essence = "application/xml"
        case "svg": essence = "image/svg+xml"
        case "txt", "text", "log", "md", "markdown", "csv", "tsv", "yaml", "yml", "ini", "conf": essence = "text/plain"
        case "png": essence = "image/png"
        case "jpg", "jpeg": essence = "image/jpeg"
        case "gif": essence = "image/gif"
        case "webp": essence = "image/webp"
        case "ico": essence = "image/x-icon"
        case "bmp": essence = "image/bmp"
        case "tiff", "tif": essence = "image/tiff"
        case "pdf": essence = "application/pdf"
        case "zip": essence = "application/zip"
        case "gz": essence = "application/gzip"
        case "wasm": essence = "application/wasm"
        case "mp3": essence = "audio/mpeg"
        case "wav": essence = "audio/wav"
        case "mp4": essence = "video/mp4"
        case "woff": essence = "font/woff"
        case "woff2": essence = "font/woff2"
        case "ttf": essence = "font/ttf"
        case "otf": essence = "font/otf"
        default: essence = "application/octet-stream"
        }
        let parts = essence.split(separator: "/", maxSplits: 1).map(String.init)
        return MIMEType(type: parts.first ?? "application", subtype: parts.count > 1 ? parts[1] : "octet-stream")
    }
}
