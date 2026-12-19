import Foundation

/// A packer plugin (Plugin System §3.1 — the WCX equivalent): a new archive
/// format the panel can enter and extract from. A format that can also be
/// written adopts `WritablePackerPlugin`.
///
/// WCX exposes an archive as a cursor: ReadHeader yields the next entry and
/// ProcessFile must be called for *every* entry, even unwanted ones, because
/// it is what advances the stream. That wart exists to serve one real
/// constraint — a solid archive is a single forward-only decode, so reaching
/// entry *n* means decoding everything before it. This protocol keeps the
/// constraint and drops the wart: `entries` is an async sequence, and
/// `extract` states plainly which entry is wanted.
public protocol PackerPlugin: Sendable {
    /// What the format supports. Derived from the protocols the plugin
    /// adopts; a proxy for a plugin in another process supplies what that
    /// plugin declared at handshake.
    var capabilities: PackerCapabilities { get }

    /// Extensions served ("mht", "chm"). Matching is case-insensitive and
    /// without the dot.
    var extensions: [String] { get }

    /// Lists the archive in storage order. Order matters: for a solid
    /// archive it is also the decode order.
    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error>

    /// Extracts one entry to `destination`. `services.progress`, when the
    /// host granted it, carries progress — and, through its return value,
    /// the only cancellation path there is.
    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws
}

/// A format that can be written (`archive.pack`, capability `.create`).
public protocol WritablePackerPlugin: PackerPlugin {
    /// Creates an archive holding `files`, all in one call.
    func pack(
        _ files: [PackerInputFile], into archive: URL, options: PackerOptions,
        services: PluginHostServices
    ) async throws
}

public extension PackerPlugin {
    var capabilities: PackerCapabilities {
        self is any WritablePackerPlugin ? [.create] : []
    }
}

/// The capability bits a packer plugin declares at handshake
/// (`packerCapabilities`). Only what `archive.pack` honours is here; the bit
/// position is part of SDK 2 and never moves.
public struct PackerCapabilities: OptionSet, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Can create a new archive (PK_CAPS_NEW).
    public static let create = PackerCapabilities(rawValue: 1 << 0)

    /// Every bit the host reads. Anything else a plugin declares is dropped.
    public static let allSupported: PackerCapabilities = [.create]
}

/// One entry as the archive describes it (WCX's tHeaderDataEx, minus the
/// 32-bit size split and the DOS attribute bits).
public struct ArchiveEntryHeader: Sendable, Equatable {
    /// Path inside the archive, slash-separated, no leading slash.
    public var path: String
    public var isDirectory: Bool
    /// Uncompressed size; nil when the format does not say until extraction.
    public var size: Int64?
    public var packedSize: Int64?
    public var modified: Date?
    public var isEncrypted: Bool
    /// Free-form format detail shown in the panel ("Deflate", "LZX:21").
    public var method: String?

    public init(
        path: String,
        isDirectory: Bool = false,
        size: Int64? = nil,
        packedSize: Int64? = nil,
        modified: Date? = nil,
        isEncrypted: Bool = false,
        method: String? = nil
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

/// A file being packed, with the name it should take inside the archive —
/// which is not derivable from the source path once "keep paths" and
/// "leave out base directory" are in play.
public struct PackerInputFile: Sendable, Equatable {
    public var source: URL
    public var pathInArchive: String

    public init(source: URL, pathInArchive: String) {
        self.source = source
        self.pathInArchive = pathInArchive
    }
}

/// What the Pack dialog asked for.
public struct PackerOptions: Sendable, Equatable {
    /// Store directory names, rather than flattening (PK_PACK_SAVE_PATHS).
    public var savePaths: Bool
    /// 0…9 where the format has levels; nil means "the format's default".
    public var compressionLevel: Int?

    public init(savePaths: Bool = true, compressionLevel: Int? = nil) {
        self.savePaths = savePaths
        self.compressionLevel = compressionLevel
    }
}
