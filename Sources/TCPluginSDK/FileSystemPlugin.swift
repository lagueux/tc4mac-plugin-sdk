import Foundation

/// A file-system plugin (Plugin System §3.2 — the WFX equivalent): a new
/// scheme in the drive bar that behaves like a directory tree. It is
/// deliberately the same handful of primitives as `RemoteTransport`: the host
/// implements the whole VFS against these, so copy, move, resume, queueing,
/// undo, search, and the Transfer Manager all come from the one tested
/// engine — the "write it once against the VFS" rule.
///
/// Where WFX has FsFindFirst/FsFindNext/FsFindClose with an opaque handle and
/// several searches open at once, this has one streaming `list`: Swift's
/// async sequence carries the same state with none of the handle bookkeeping.
///
/// This is the read-only core. Each write the wire carries is its own
/// protocol (`WritableFileSystemPlugin`, `DeletableFileSystemPlugin`,
/// `DirectoryCreatingFileSystemPlugin`, `RenamableFileSystemPlugin`,
/// `ResumableFileSystemPlugin`); a plugin adopts the ones it implements and
/// its `capabilities` follow from them.
public protocol FileSystemPlugin: Sendable {
    /// What this plugin can do, so the host enables only what works. Derived
    /// from the capability protocols the plugin adopts; a proxy for a plugin
    /// in another process supplies what that plugin declared at handshake.
    var capabilities: FileSystemPluginCapabilities { get }

    /// Called by the SDK runtime once the handshake is done. `services` holds
    /// what the host granted, the only way a file-system plugin reaches
    /// progress reporting. The default does nothing.
    func connect(services: PluginHostServices) async throws

    /// Called by the SDK runtime when the host closes the plugin's input: the
    /// place to end a session or drop a connection. The default does nothing.
    func disconnect() async

    /// Streams a directory in batches, like every other VFS backend.
    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error>
    func stat(_ path: String) async throws -> PluginPayload.Entry

    /// Opens `path` for reading from `offset` (resume). Bytes are PULLED a
    /// chunk at a time (SDK 2), so memory stays bounded whatever the size.
    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream
}

/// A plugin that can create files (`fs.openWrite`, capability `.write`).
public protocol WritableFileSystemPlugin: FileSystemPlugin {
    /// Opens `path` for writing. Nothing may appear under `path` until the
    /// stream commits, and an abort leaves no trace. Resumable plugins
    /// receive `resumeAt` — the byte offset already present at the destination.
    func openWrite(_ path: String, resumeAt: UInt64?) async throws -> any PluginWriteStream
}

/// A plugin that can remove files and folders (`fs.delete`, `.delete`).
public protocol DeletableFileSystemPlugin: FileSystemPlugin {
    func delete(_ path: String, isDirectory: Bool) async throws
}

/// A plugin that can create folders (`fs.makeDirectory`, `.makeDirectory`).
public protocol DirectoryCreatingFileSystemPlugin: FileSystemPlugin {
    func makeDirectory(_ path: String) async throws
}

/// A plugin that can rename, move or copy inside its own namespace
/// (`fs.rename`, `.rename`) — WFX's FsRenMovFile, which is why
/// remote-to-remote copying never round-trips through a local file.
public protocol RenamableFileSystemPlugin: FileSystemPlugin {
    func rename(_ path: String, to newPath: String, copy: Bool) async throws
}

/// A plugin that can say what already exists at a destination before any
/// bytes move (`fs.probe`, `.resume`). This is WFX's two-call protocol
/// (FsGetFile/FsPutFile called once with no OVERWRITE flag, answering
/// FS_FILE_EXISTS or FS_FILE_EXISTSRESUMEALLOWED) made explicit, so the
/// collision dialog can offer Resume truthfully instead of guessing.
public protocol ResumableFileSystemPlugin: FileSystemPlugin {
    func probe(_ path: String) async throws -> PluginDestinationState
}

public extension FileSystemPlugin {
    var capabilities: FileSystemPluginCapabilities {
        var declared: FileSystemPluginCapabilities = []
        if self is any WritableFileSystemPlugin { declared.insert(.write) }
        if self is any DeletableFileSystemPlugin { declared.insert(.delete) }
        if self is any DirectoryCreatingFileSystemPlugin { declared.insert(.makeDirectory) }
        if self is any RenamableFileSystemPlugin { declared.insert(.rename) }
        if self is any ResumableFileSystemPlugin { declared.insert(.resume) }
        return declared
    }

    func connect(services: PluginHostServices) async throws {}
    func disconnect() async {}
}

/// The capability bits a file-system plugin declares at handshake
/// (`fileSystemCapabilities`), one per write the wire carries. The host reads
/// each of them: an action the plugin cannot do is refused rather than
/// offered and then failed. Bit positions are part of SDK 2 and never move.
public struct FileSystemPluginCapabilities: OptionSet, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let write = FileSystemPluginCapabilities(rawValue: 1 << 0)
    public static let delete = FileSystemPluginCapabilities(rawValue: 1 << 1)
    public static let makeDirectory = FileSystemPluginCapabilities(rawValue: 1 << 2)
    public static let rename = FileSystemPluginCapabilities(rawValue: 1 << 3)
    /// Uploads can continue from an offset (FS_FILE_EXISTSRESUMEALLOWED).
    public static let resume = FileSystemPluginCapabilities(rawValue: 1 << 4)

    /// Every bit the host reads. Anything else a plugin declares is dropped.
    public static let allSupported: FileSystemPluginCapabilities =
        [.write, .delete, .makeDirectory, .rename, .resume]
}

/// What `probe` found at a destination.
public enum PluginDestinationState: Sendable, Equatable {
    case absent
    case exists
    /// Exists and an interrupted upload can continue from `offset`.
    case existsResumable(offset: UInt64)
    /// The plugin cannot say cheaply; the engine falls back to its own check.
    case unknown
}

/// An open file being read (SDK 2): each `read` returns up to `maxBytes` of
/// the next bytes, and an EMPTY result means end of file.
public protocol PluginReadStream: Sendable {
    func read(upTo maxBytes: Int) async throws -> Data
    func close() async
}

/// An open file being written (SDK 2): chunks arrive in order; `commit`
/// publishes the file under its name, `abort` discards everything.
public protocol PluginWriteStream: Sendable {
    func write(_ data: Data) async throws
    func commit() async throws
    func abort() async
}
