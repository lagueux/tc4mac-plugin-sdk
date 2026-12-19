import Foundation

/// Runs a tc4mac out-of-process plugin over length-prefixed JSON pipes
/// (Plugin System §2).
///
/// A plugin constructs a `PluginServer` with whichever category protocols it
/// implements and calls `await server.run()` from `main.swift`. The server
/// handles framing, the `hello` handshake (including `HostHello` service
/// negotiation), concurrent request dispatch, per-handle serialization,
/// `cancel` notifications, negotiated keep-alive progress frames, and cleanup
/// when standard input closes.
public struct PluginServer: Sendable {
    public let id: String
    public let displayName: String
    public let fileSystem: (any FileSystemPlugin)?
    public let packer: (any PackerPlugin)?
    public let viewer: (any ViewerPlugin)?
    public let content: (any ContentProvider)?

    public init(
        id: String,
        displayName: String,
        fileSystem: (any FileSystemPlugin)? = nil,
        packer: (any PackerPlugin)? = nil,
        viewer: (any ViewerPlugin)? = nil,
        content: (any ContentProvider)? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.fileSystem = fileSystem
        self.packer = packer
        self.viewer = viewer
        self.content = content
    }

    /// Reads framed requests from `input`, dispatches them to the configured
    /// plugin implementations, and writes framed replies to `output` until
    /// `input` reaches end of file or produces an unreadable frame.
    public func run(
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) async {
        let reader = ServerFrameReader(handle: input)
        let writer = ServerFrameWriter(handle: output)
        let session = PluginServerSession(server: self, writer: writer)

        await withTaskCancellationHandler {
            while !Task.isCancelled {
                let frame: Data
                do {
                    guard let nextFrame = try await reader.next() else { break }
                    frame = nextFrame
                } catch {
                    break
                }
                guard let request = try? PluginWire.decode(PluginWire.Request.self, from: frame)
                else { continue }

                switch request.method {
                case PluginWire.Method.hello:
                    await session.handleHello(request)
                case PluginWire.Method.cancel:
                    await session.handleCancel(request)
                default:
                    await session.startRequest(request)
                }
            }
            await session.drainAndCleanUp()
        } onCancel: {
            Task { await session.cancelInFlight() }
        }
    }
}
