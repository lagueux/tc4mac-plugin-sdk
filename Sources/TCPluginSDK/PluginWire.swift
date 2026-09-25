import Foundation

/// The host↔plugin wire (Plugin System §2). A plugin is a separate process:
/// requests and responses are length-prefixed JSON frames over its standard
/// input and output — the same shape the SFTP transport uses, and for the
/// same reasons. It is language-agnostic (the SDK promises Swift, C, and
/// Rust plugins), it needs no installation ceremony beyond dropping a
/// `.tcplugin` bundle in the folder, and a crashed plugin is a closed pipe
/// rather than a crashed app.
///
/// Each method's payload is its own `Codable` type, carried as raw JSON, so
/// adding a method or a field never changes this envelope.

/// Which `PluginError` a wire failure carries.
public enum PluginErrorKind: String, Codable, Sendable {
    case notFound, alreadyExists, permissionDenied, cancelled, notSupported, failed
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
        /// batch, a slice of a file); the host keeps reading until true.
        public var isFinal: Bool

        public init(
            id: Int, payload: Data? = nil, error: ErrorPayload? = nil, isFinal: Bool = true
        ) {
            self.id = id
            self.payload = payload
            self.error = error
            self.isFinal = isFinal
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

    /// The methods a plugin may implement. A plugin answers `notSupported`
    /// for anything outside what its manifest declares.
    public enum Method {
        /// Handshake: the host sends its version, the plugin replies with
        /// what it is. Always first, so a mismatch is caught before any work.
        public static let hello = "hello"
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
        public static let execute = "fs.execute"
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

    /// The most a read or write chunk carries. Base64 inside JSON makes a
    /// frame ~4/3 of this plus the envelope — far under `maxFrameLength`.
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

// MARK: - Payloads

/// Payloads are small and explicit so both sides stay readable. File bytes
/// travel base64 inside JSON in bounded chunks (SDK 2) — ~4/3 the wire size,
/// the one place this wire is wasteful.
public enum PluginPayload {
    public struct Path: Codable, Sendable {
        public var path: String
        public init(path: String) { self.path = path }
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var name: String
        public var isDirectory: Bool
        public var size: Int64?
        public var modified: Date?
        public var posixPermissions: UInt16?

        public init(
            name: String, isDirectory: Bool, size: Int64? = nil,
            modified: Date? = nil, posixPermissions: UInt16? = nil
        ) {
            self.name = name
            self.isDirectory = isDirectory
            self.size = size
            self.modified = modified
            self.posixPermissions = posixPermissions
        }
    }

    public struct Entries: Codable, Sendable {
        public var entries: [Entry]
        public init(entries: [Entry]) { self.entries = entries }
    }

    public struct Chunk: Codable, Sendable {
        public var data: Data
        public init(data: Data) { self.data = data }
    }

    /// fs.openRead: read `path` starting `offset` bytes in (resume).
    public struct OpenRead: Codable, Sendable {
        public var path: String
        public var offset: UInt64
        public init(path: String, offset: UInt64 = 0) {
            self.path = path
            self.offset = offset
        }
    }

    /// fs.openWrite: bytes for `path`, which must stay INVISIBLE under that
    /// name until fs.commitWrite (stage under another name, publish on commit)
    /// and vanish on fs.abortWrite — the all-or-nothing publish every tc4mac
    /// backend gives. `resumeAt`: the offset already present, for plugins
    /// declaring `.resume`.
    public struct OpenWrite: Codable, Sendable {
        public var path: String
        public var resumeAt: UInt64?
        public init(path: String, resumeAt: UInt64? = nil) {
            self.path = path
            self.resumeAt = resumeAt
        }
    }

    /// The reply to fs.openRead / fs.openWrite, and the argument of every
    /// call on that open file. Handles are the plugin's to number.
    public struct Handle: Codable, Sendable, Equatable {
        public var handle: Int
        public init(handle: Int) { self.handle = handle }
    }

    /// fs.readChunk: up to `maxBytes` (never above `PluginWire.maxChunkBytes`)
    /// of the next bytes. The reply is a `Chunk`; an EMPTY chunk means end
    /// of file.
    public struct ReadChunk: Codable, Sendable {
        public var handle: Int
        public var maxBytes: Int
        public init(handle: Int, maxBytes: Int) {
            self.handle = handle
            self.maxBytes = maxBytes
        }
    }

    /// fs.writeChunk: the next bytes, in order. The reply is empty; the host
    /// sends the next chunk only after it.
    public struct WriteChunk: Codable, Sendable {
        public var handle: Int
        public var data: Data
        public init(handle: Int, data: Data) {
            self.handle = handle
            self.data = data
        }
    }

    public struct Delete: Codable, Sendable {
        public var path: String
        public var isDirectory: Bool
        public init(path: String, isDirectory: Bool) {
            self.path = path
            self.isDirectory = isDirectory
        }
    }

    public struct Rename: Codable, Sendable {
        public var path: String
        public var newPath: String
        public var copy: Bool
        public init(path: String, newPath: String, copy: Bool) {
            self.path = path
            self.newPath = newPath
            self.copy = copy
        }
    }

    /// One archive entry on the wire — `ArchiveEntryHeader` without the
    /// types JSON cannot carry directly.
    public struct ArchiveEntry: Codable, Sendable, Equatable {
        public var path: String
        public var isDirectory: Bool
        public var size: Int64?
        public var packedSize: Int64?
        public var modified: Date?
        public var isEncrypted: Bool
        public var method: String?

        public init(
            path: String, isDirectory: Bool = false, size: Int64? = nil,
            packedSize: Int64? = nil, modified: Date? = nil,
            isEncrypted: Bool = false, method: String? = nil
        ) {
            self.path = path
            self.isDirectory = isDirectory
            self.size = size
            self.packedSize = packedSize
            self.modified = modified
            self.isEncrypted = isEncrypted
            self.method = method
        }
    }

    public struct ArchiveEntries: Codable, Sendable {
        public var entries: [ArchiveEntry]
        public init(entries: [ArchiveEntry]) { self.entries = entries }
    }

    /// Which archive, and where the extracted file should land.
    public struct Extract: Codable, Sendable {
        public var archive: String
        public var entry: String
        public var destination: String

        public init(archive: String, entry: String, destination: String) {
            self.archive = archive
            self.entry = entry
            self.destination = destination
        }
    }

    /// Files to add, with the names they take inside the archive.
    /// One file being added, with the name it takes inside the archive.
    public struct PackInput: Codable, Sendable {
        public var source: String
        public var pathInArchive: String
        public init(source: String, pathInArchive: String) {
            self.source = source
            self.pathInArchive = pathInArchive
        }
    }

    public struct Pack: Codable, Sendable {
        public var archive: String
        public var files: [PackInput]
        public var savePaths: Bool
        public var compressionLevel: Int?

        public init(
            archive: String, files: [PackInput], savePaths: Bool = true,
            compressionLevel: Int? = nil
        ) {
            self.archive = archive
            self.files = files
            self.savePaths = savePaths
            self.compressionLevel = compressionLevel
        }
    }

    /// A file offered to a viewer plugin, with the first bytes so it can
    /// sniff a header without opening anything.
    public struct ViewFile: Codable, Sendable {
        public var path: String
        public var prefix: Data
        public var options: Int

        public init(path: String, prefix: Data, options: Int = 0) {
            self.path = path
            self.prefix = prefix
            self.options = options
        }
    }

    public struct ViewPriority: Codable, Sendable {
        public var priority: Int
        public init(priority: Int) { self.priority = priority }
    }

    /// Rendered content: `kind` names the case, and exactly one payload
    /// field carries it.
    /// One labelled row of a properties view.
    public struct ViewProperty: Codable, Sendable {
        public var group: String?
        public var name: String
        public var value: String
        public init(group: String? = nil, name: String, value: String) {
            self.group = group
            self.name = name
            self.value = value
        }
    }

    public struct ViewContent: Codable, Sendable {
        public var kind: String  // text | html | image | pdf | properties
        public var text: String?
        public var data: Data?
        public var properties: [ViewProperty]?

        public init(
            kind: String, text: String? = nil, data: Data? = nil,
            properties: [ViewProperty]? = nil
        ) {
            self.kind = kind
            self.text = text
            self.data = data
            self.properties = properties
        }
    }

    /// One field a content plugin offers.
    public struct Field: Codable, Sendable {
        public var id: String
        public var displayName: String
        public var kind: String
        public init(id: String, displayName: String, kind: String) {
            self.id = id
            self.displayName = displayName
            self.kind = kind
        }
    }

    public struct Fields: Codable, Sendable {
        public var fields: [Field]
        public init(fields: [Field]) { self.fields = fields }
    }

    /// Which field, for which file.
    public struct FieldRequest: Codable, Sendable {
        public var field: String
        public var path: String
        public init(field: String, path: String) {
            self.field = field
            self.path = path
        }
    }

    public struct DestinationState: Codable, Sendable, Equatable {
        public var state: String  // absent | exists | resumable | unknown
        public var offset: UInt64?
        public init(state: String, offset: UInt64? = nil) {
            self.state = state
            self.offset = offset
        }
    }
}
