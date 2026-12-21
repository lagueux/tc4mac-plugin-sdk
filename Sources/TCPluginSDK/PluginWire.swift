import Foundation

/// The host↔plugin wire (Plugin System §2). A plugin is a separate process:
/// requests and responses are length-prefixed JSON frames over its standard
/// input and output — the same shape the SFTP transport uses, and for the
/// same reasons. It is language-agnostic (the SDK promises Swift, C, and
/// Rust plugins), it needs no installation ceremony beyond dropping a
/// `.tc4mplugin` bundle in the folder, and a crashed plugin is a closed pipe
/// rather than a crashed app.
///
/// Each method's payload is its own `Codable` type encoded as UTF-8 JSON and
/// carried in the envelope's `payload` field (`Data`, serialized as RFC 4648
/// base64 on SDK 2), so adding a method or a field never changes this envelope.
/// See `PluginWireCodec.swift` for the frozen JSON strategies.

/// Which `PluginError` a wire failure carries.
///
/// Unknown string values decode leniently as `.failed` so a newer plugin
/// introducing a new error kind fails only that request instead of closing the
/// whole connection; non-string JSON values still fail decoding.
public enum PluginErrorKind: String, Codable, Sendable {
    case notFound, alreadyExists, permissionDenied, cancelled, notSupported, failed

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PluginErrorKind(rawValue: raw) ?? .failed
    }
}

public enum PluginWire {
    /// Frames bigger than this are refused: a corrupt or hostile length must
    /// not make the host allocate arbitrarily.
    public static let maxFrameLength = 64 * 1024 * 1024

    public struct Request: Codable, Sendable {
        public var id: Int
        public var method: String
        /// JSON payload for `method`, empty when it takes none.
        public var payload: Data

        public init(id: Int, method: String, payload: Data = Data()) {
            self.id = id
            self.method = method
            self.payload = payload
        }
    }

    public struct Response: Codable, Sendable {
        public var id: Int
        public var payload: Data?
        public var error: ErrorPayload?
        /// False for an intermediate chunk of a streamed reply (a directory
        /// batch) or a non-final keep-alive frame on a negotiated long
        /// single-reply request (only when `HostServices.singleReplyKeepAlive`
        /// is set in `HostHello.services`); the host keeps reading until true.
        /// When absent on decode, defaults to `true` (final); an explicit JSON
        /// `null` is a decoding error. The encoder always writes `isFinal`.
        public var isFinal: Bool

        public init(
            id: Int, payload: Data? = nil, error: ErrorPayload? = nil, isFinal: Bool = true
        ) {
            self.id = id
            self.payload = payload
            self.error = error
            self.isFinal = isFinal
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            payload = try container.decodeIfPresent(Data.self, forKey: .payload)
            error = try container.decodeIfPresent(ErrorPayload.self, forKey: .error)
            // Absent means final (true); an explicit JSON null is a decoding error.
            isFinal = container.contains(.isFinal)
                ? try container.decode(Bool.self, forKey: .isFinal)
                : true
        }
    }

    /// `PluginError` on the wire.
    public struct ErrorPayload: Codable, Sendable, Equatable {
        public var kind: PluginErrorKind
        public var detail: String

        public init(kind: PluginErrorKind, detail: String) {
            self.kind = kind
            self.detail = detail
        }

        public init(_ error: PluginError) {
            switch error {
            case .notFound(let what): self = .init(kind: .notFound, detail: what)
            case .alreadyExists(let what): self = .init(kind: .alreadyExists, detail: what)
            case .permissionDenied(let what): self = .init(kind: .permissionDenied, detail: what)
            case .cancelled: self = .init(kind: .cancelled, detail: "")
            case .notSupported(let what): self = .init(kind: .notSupported, detail: what)
            case .failed(let what): self = .init(kind: .failed, detail: what)
            }
        }

        public var error: PluginError {
            switch kind {
            case .notFound: return .notFound(detail)
            case .alreadyExists: return .alreadyExists(detail)
            case .permissionDenied: return .permissionDenied(detail)
            case .cancelled: return .cancelled
            case .notSupported: return .notSupported(detail)
            case .failed: return .failed(detail)
            }
        }
    }

    /// Host capabilities advertised in `HostHello.services`.
    ///
    /// Bit assignments are frozen across tc4 hosts on SDK 2. Plugins must
    /// ignore unknown bits, and must send non-final keep-alive frames on
    /// single-reply requests only when `.singleReplyKeepAlive` is set.
    public struct HostServices: OptionSet, Sendable, Equatable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// Bit 0 (`1`): the host accepts non-final (`isFinal: false`)
        /// keep-alive frames on long single-reply requests, each extending the
        /// inactivity deadline (optionally carrying `PluginPayload.Progress`).
        public static let singleReplyKeepAlive = HostServices(rawValue: 1 << 0)

        /// Bit 1 (`2`): the host sends `cancel` (`PluginPayload.Cancel`)
        /// notifications when cancelling or timing out an in-flight request.
        public static let requestCancellation = HostServices(rawValue: 1 << 1)
    }

    /// The methods a plugin may implement. A plugin answers `notSupported`
    /// for anything outside what its manifest declares.
    public enum Method {
        /// Handshake: the host sends `HostHello` (app version, SDK range, and
        /// active host-service bits), the plugin replies with `Hello`. Always
        /// first, so a mismatch is caught before any work.
        public static let hello = "hello"
        /// Cooperative cancellation: the host sends `PluginPayload.Cancel`
        /// naming an in-flight wire request id, under its own fresh envelope
        /// id. Fire-and-forget: the host does not await a reply, and any
        /// `notSupported` reply from an older plugin is dropped cleanly.
        public static let cancel = "cancel"
        // File-system plugin
        public static let list = "fs.list"
        public static let stat = "fs.stat"
        // Bytes move by PULL (SDK 2): the host opens a handle and asks for the
        // next chunk only when it has room, so neither side ever holds more
        // than a chunk or two — whatever the file size. SDK 1's fs.read
        // pushed a whole file as fast as the plugin could, and fs.write sent
        // the whole file as ONE frame (so nothing past ~48 MB could be
        // written at all) — audit 2026-08-31 C7.
        public static let openRead = "fs.openRead"
        public static let readChunk = "fs.readChunk"
        public static let closeRead = "fs.closeRead"
        public static let openWrite = "fs.openWrite"
        public static let writeChunk = "fs.writeChunk"
        public static let commitWrite = "fs.commitWrite"
        public static let abortWrite = "fs.abortWrite"
        public static let makeDirectory = "fs.mkdir"
        public static let delete = "fs.delete"
        public static let rename = "fs.rename"
        public static let probe = "fs.probe"
        // Packer plugin
        public static let archiveEntries = "archive.entries"
        public static let archiveExtract = "archive.extract"
        public static let archivePack = "archive.pack"
        // Viewer plugin
        public static let viewerPriority = "viewer.priority"
        public static let viewerRender = "viewer.render"
        // Content plugin
        public static let contentFields = "content.fields"
        public static let contentValue = "content.value"
    }

    /// The host's payload for `hello`.
    ///
    /// Shipped SDK 2 plugins that ignore `request.payload` on `hello` (the four
    /// official sample plugins and tolerant decoders) work unchanged. For a
    /// plugin talking to an older host that sent `{}` on `hello`, an empty JSON
    /// object decodes to the legacy fallback (`hostVersion: nil`,
    /// `minimumSDKVersion: PluginWire.minimumSDKVersion`,
    /// `sdkVersion: PluginWire.sdkVersion`, `services: 0`).
    ///
    /// `services` carries a `PluginWire.HostServices` bitmask. A plugin must
    /// ignore bits it does not know and must send non-final single-reply
    /// keep-alives only when `.singleReplyKeepAlive` is set.
    public struct HostHello: Codable, Sendable, Equatable {
        /// Host marketing version (e.g. `"1.0"`), or `nil` when decoded from a
        /// legacy `{}` handshake sent by an older host.
        public var hostVersion: String?
        public var minimumSDKVersion: Int
        public var sdkVersion: Int
        /// Host-owned capability bitmask (`PluginWire.HostServices`); a plugin
        /// must ignore unknown bits.
        public var services: Int

        /// Typed view over the `services` bitmask.
        public var hostServices: HostServices {
            HostServices(rawValue: services)
        }

        public init(
            hostVersion: String?,
            minimumSDKVersion: Int = PluginWire.minimumSDKVersion,
            sdkVersion: Int = PluginWire.sdkVersion,
            services: Int = 0
        ) {
            self.hostVersion = hostVersion
            self.minimumSDKVersion = minimumSDKVersion
            self.sdkVersion = sdkVersion
            self.services = services
        }

        /// The legacy fallback decoded from `{}` sent by an older host.
        public static let legacy = HostHello(
            hostVersion: nil,
            minimumSDKVersion: PluginWire.minimumSDKVersion,
            sdkVersion: PluginWire.sdkVersion,
            services: 0)

        public init(from decoder: Decoder) throws {
            let raw = try decoder.container(keyedBy: AnyCodingKey.self)
            if raw.allKeys.isEmpty {
                self = Self.legacy
                return
            }
            let container = try decoder.container(keyedBy: HostHelloCodingKeys.self)
            hostVersion = try container.decode(String.self, forKey: .hostVersion)
            minimumSDKVersion = try container.decode(Int.self, forKey: .minimumSDKVersion)
            sdkVersion = try container.decode(Int.self, forKey: .sdkVersion)
            services = try container.decode(Int.self, forKey: .services)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: HostHelloCodingKeys.self)
            guard let hostVersion else {
                guard self == Self.legacy else {
                    throw EncodingError.invalidValue(
                        self,
                        EncodingError.Context(
                            codingPath: encoder.codingPath,
                            debugDescription:
                                "HostHello without hostVersion must match HostHello.legacy" // l10n:exempt: diagnostic
                        ))
                }
                return
            }
            try container.encode(hostVersion, forKey: .hostVersion)
            try container.encode(minimumSDKVersion, forKey: .minimumSDKVersion)
            try container.encode(sdkVersion, forKey: .sdkVersion)
            try container.encode(services, forKey: .services)
        }
    }

    /// The plugin's answer to `hello`.
    public struct Hello: Codable, Sendable, Equatable {
        public var id: String
        public var displayName: String
        public var sdkVersion: Int
        /// Raw value of `FileSystemPluginCapabilities`, when it serves a
        /// file system.
        public var fileSystemCapabilities: Int?
        /// Raw value of `PackerCapabilities`, when it serves an archive
        /// format, with the extensions it claims.
        public var packerCapabilities: Int?
        public var packerExtensions: [String]?

        public init(
            id: String, displayName: String, sdkVersion: Int = PluginWire.sdkVersion,
            fileSystemCapabilities: Int? = nil,
            packerCapabilities: Int? = nil, packerExtensions: [String]? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.sdkVersion = sdkVersion
            self.fileSystemCapabilities = fileSystemCapabilities
            self.packerCapabilities = packerCapabilities
            self.packerExtensions = packerExtensions
        }
    }

    /// Bumped when the envelope or a payload changes incompatibly. The host
    /// refuses a plugin built against a newer one rather than guessing.
    public static let sdkVersion = 2

    /// The oldest plugin SDK the host still speaks. SDK 2 replaced the push-
    /// style fs.read / fs.write with pull-style handles; nothing had shipped,
    /// so there is no SDK-1 compatibility path (owner 2026-09-25).
    public static let minimumSDKVersion = 2

    /// The most a read or write chunk carries. `Chunk.data` / `WriteChunk.data`
    /// is base64 inside the inner JSON, which is itself base64 inside the
    /// envelope's `payload`, so a chunk expands to ~16/9 of raw size (~14.2 MiB
    /// for 8 MiB) — still well under `maxFrameLength`.
    public static let maxChunkBytes = 8 << 20

    // MARK: - Framing

    /// One frame: a 4-byte big-endian length, then the JSON.
    public static func frame(_ payload: Data) -> Data {
        var framed = Data(capacity: payload.count + 4)
        let length = UInt32(payload.count)
        framed.append(UInt8(truncatingIfNeeded: length >> 24))
        framed.append(UInt8(truncatingIfNeeded: length >> 16))
        framed.append(UInt8(truncatingIfNeeded: length >> 8))
        framed.append(UInt8(truncatingIfNeeded: length))
        framed.append(payload)
        return framed
    }

    /// `frame` for the HOST side (audit 2026-08-31 C7): refuses a payload the
    /// receiver would reject anyway — and one a UInt32 length cannot even
    /// describe, where `frame` itself would TRAP. `frame` keeps its signature
    /// because plugin authors compile against it from the public SDK.
    public static func checkedFrame(_ payload: Data) throws -> Data {
        guard payload.count <= maxFrameLength else {
            throw PluginError.failed(
                "message too large for the plugin wire: \(payload.count) bytes, max \(maxFrameLength)") // l10n:exempt: diagnostic
        }
        return frame(payload)
    }

    /// The frame length from a 4-byte header, refusing an implausible one.
    public static func frameLength(_ header: Data) throws -> Int {
        guard header.count == 4 else {
            throw PluginError.failed("short frame header") // l10n:exempt: diagnostic
        }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= maxFrameLength else {
            throw PluginError.failed("frame length out of range: \(length)") // l10n:exempt: diagnostic
        }
        return length
    }
}

private enum HostHelloCodingKeys: String, CodingKey {
    case hostVersion, minimumSDKVersion, sdkVersion, services
}

/// Dynamic coding key used by `PluginWire.HostHello` to detect a genuinely
/// empty legacy `{}` JSON object without confusing it with an object that
/// contains only unrecognized keys.
private struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
