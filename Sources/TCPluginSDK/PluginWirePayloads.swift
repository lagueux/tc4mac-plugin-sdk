import Foundation

/// Payloads are small and explicit so both sides stay readable. On SDK 2,
/// file bytes travel base64 inside the inner JSON, which is itself base64 in
/// the envelope's `payload` — ~16/9 of the raw size in bounded chunks.
public enum PluginPayload {
    /// `cancel`: asks the plugin to stop the in-flight wire request with id `id`.
    public struct Cancel: Codable, Sendable, Equatable {
        public var id: Int
        public init(id: Int) { self.id = id }
    }

    /// Optional payload of a non-final keep-alive `Response` (`isFinal == false`)
    /// on a negotiated long single-reply request. A plugin that only wants to
    /// extend its inactivity deadline may omit `payload` (`nil` or empty); one
    /// that knows its progress may send `Progress` so the host can forward it to
    /// `PluginProgressReporting.report(_:)`.
    public struct Progress: Codable, Sendable, Equatable {
        public var source: String?
        public var destination: String?
        public var bytesTransferred: Int64?
        public var totalBytes: Int64?
        public var percent: Int?

        public init(
            source: String? = nil, destination: String? = nil,
            bytesTransferred: Int64? = nil, totalBytes: Int64? = nil, percent: Int? = nil
        ) {
            self.source = source
            self.destination = destination
            self.bytesTransferred = bytesTransferred
            self.totalBytes = totalBytes
            self.percent = percent
        }
    }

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

    /// Rendered content: `kind` names the case, and exactly one payload
    /// field carries it.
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
