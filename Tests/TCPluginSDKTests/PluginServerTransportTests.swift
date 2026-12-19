import Foundation
import Synchronization
import TCPluginSDK
import Testing

private struct TransportTestFileSystem: WritableFileSystemPlugin {
    let listEntered: AsyncSignal?
    let listCancelled: AsyncSignal?
    let readClosed: AsyncSignal?
    let writeAborted: AsyncSignal?
    let disconnected: AsyncSignal?
    let errorToThrow: (any Error)?

    init(
        listEntered: AsyncSignal? = nil,
        listCancelled: AsyncSignal? = nil,
        readClosed: AsyncSignal? = nil,
        writeAborted: AsyncSignal? = nil,
        disconnected: AsyncSignal? = nil,
        errorToThrow: (any Error)? = nil
    ) {
        self.listEntered = listEntered
        self.listCancelled = listCancelled
        self.readClosed = readClosed
        self.writeAborted = writeAborted
        self.disconnected = disconnected
        self.errorToThrow = errorToThrow
    }

    func disconnect() async {
        disconnected?.signal()
    }

    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        let entered = listEntered
        let cancelled = listCancelled
        return AsyncThrowingStream { continuation in
            if path == "/blocked" {
                let gate = AsyncSignal()
                continuation.onTermination = { _ in
                    cancelled?.signal()
                    gate.signal()
                }
                Task {
                    entered?.signal()
                    await gate.wait()
                    continuation.finish(throwing: CancellationError())
                }
                return
            }
            continuation.yield([PluginPayload.Entry(name: "ok.txt", isDirectory: false, size: 1)])
            continuation.finish()
        }
    }

    func stat(_ path: String) async throws -> PluginPayload.Entry {
        if let errorToThrow { throw errorToThrow }
        return PluginPayload.Entry(name: (path as NSString).lastPathComponent, isDirectory: false, size: 7)
    }

    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        TrackedReadStream(onClose: readClosed)
    }

    func openWrite(_ path: String, resumeAt: UInt64?) async throws -> any PluginWriteStream {
        TrackedWriteStream(onAbort: writeAborted)
    }
}

private struct TrackedReadStream: PluginReadStream {
    let onClose: AsyncSignal?
    func read(upTo maxBytes: Int) async throws -> Data { Data() }
    func close() async { onClose?.signal() }
}

private struct TrackedWriteStream: PluginWriteStream {
    let onAbort: AsyncSignal?
    func write(_ data: Data) async throws {}
    func commit() async throws {}
    func abort() async { onAbort?.signal() }
}

private final class HostHelloRecordingPacker: PackerPlugin {
    let lastServices = Mutex<PluginHostServices?>(nil)
    var extensions: [String] { ["demo"] }

    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws {
        lastServices.withLock { $0 = services }
    }
}

private struct OversizedViewer: ViewerPlugin {
    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .preferred }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        .text(String(repeating: "a", count: PluginWire.maxFrameLength + 1024))
    }
}

private struct SimpleContentProvider: ContentProvider {
    var providerID: String { "com.example.content" }
    func fields() -> [FieldDescriptor] { [] }
    func value(of field: FieldID, forFileAt url: URL) async throws -> FieldValue? { nil }
}

@Suite("PluginServer transport, handshake, errors, cancel and shutdown", .timeLimit(.minutes(1)))
struct PluginServerTransportTests {
    @Test("handshake reflects derived capabilities, ignores unknown host bits, and handles legacy hello")
    func handshakeReflectsCapabilitiesAndLegacyHostHello() async throws {
        let packer = HostHelloRecordingPacker()
        let server = PluginServer(
            id: "com.example.combined",
            displayName: "Combined",
            fileSystem: TransportTestFileSystem(),
            packer: packer)
        let client = PipeClient()
        let task = client.start(server)
        defer { Task { await client.finish(task) } }

        // Full HostHello with unknown high bits (0x00FF).
        let hello = try await client.hello(services: 0x00FF)
        #expect(hello.id == "com.example.combined")
        #expect(hello.displayName == "Combined")
        #expect(hello.sdkVersion == PluginWire.sdkVersion)
        #expect(hello.fileSystemCapabilities == FileSystemPluginCapabilities.write.rawValue)
        #expect(hello.packerCapabilities == 0)
        #expect(hello.packerExtensions == ["demo"])

        // Legacy `{}` and empty `Data()` on hello both decode with hostServices == [].
        for rawPayload in [Data("{}".utf8), Data()] {
            let legacyPacker = HostHelloRecordingPacker()
            let legacyClient = PipeClient()
            let legacyTask = legacyClient.start(PluginServer(
                id: "com.example.legacy",
                displayName: "Legacy",
                packer: legacyPacker))
            try legacyClient.sendRequest(id: 1, method: PluginWire.Method.hello, payload: rawPayload)
            let greeting = try #require(try await legacyClient.readResponse())
            #expect(greeting.error == nil)
            try legacyClient.sendRequest(
                id: 2,
                method: PluginWire.Method.archiveExtract,
                value: PluginPayload.Extract(archive: "/a.demo", entry: "f", destination: "/tmp/f"))
            let extractReply = try #require(try await legacyClient.readResponse())
            #expect(extractReply.error == nil)
            let services = try #require(legacyPacker.lastServices.withLock { $0 })
            #expect(services.granted == [])
            #expect(services.progress == nil)
            #expect(!services.supportsCancellation)
            await legacyClient.finish(legacyTask)
        }
    }

    @Test("PluginError variants, Swift errors, unknown methods, and oversized replies keep the server alive")
    func errorRepliesKeepServerAlive() async throws {
        struct ErrorCase {
            let error: PluginError
            let kind: PluginErrorKind
            let detail: String
        }
        let cases: [ErrorCase] = [
            ErrorCase(error: .notFound("missing"), kind: .notFound, detail: "missing"),
            ErrorCase(error: .alreadyExists("dup"), kind: .alreadyExists, detail: "dup"),
            ErrorCase(error: .permissionDenied("denied"), kind: .permissionDenied, detail: "denied"),
            ErrorCase(error: .cancelled, kind: .cancelled, detail: ""),
            ErrorCase(error: .notSupported("nope"), kind: .notSupported, detail: "nope"),
            ErrorCase(error: .failed("boom"), kind: .failed, detail: "boom")
        ]
        for (index, item) in cases.enumerated() {
            let client = PipeClient()
            let task = client.start(PluginServer(
                id: "com.example.err.\(index)",
                displayName: "Err",
                fileSystem: TransportTestFileSystem(errorToThrow: item.error)))
            _ = try await client.hello()
            try client.sendRequest(id: 2, method: PluginWire.Method.stat, value: PluginPayload.Path(path: "/x"))
            let reply = try #require(try await client.readResponse())
            #expect(reply.error == PluginWire.ErrorPayload(kind: item.kind, detail: item.detail))
            await client.finish(task)
        }

        // Non-PluginError (DecodingError) preserves key detail, unknown method and unconfigured category
        // return .notSupported, and an oversized reply fails alone.
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.mixed",
            displayName: "Mixed",
            viewer: OversizedViewer(),
            content: SimpleContentProvider()))
        _ = try await client.hello()

        // Malformed payload for content.value triggers DecodingError naming the missing key.
        try client.sendRequest(id: 2, method: PluginWire.Method.contentValue, payload: Data("{}".utf8))
        let decodeErr = try #require(try await client.readResponse())
        #expect(decodeErr.error?.kind == .failed)
        #expect(decodeErr.error?.detail.contains("field") == true)

        // Unknown method -> .notSupported.
        try client.sendRequest(id: 3, method: "bogus.method")
        let unknown = try #require(try await client.readResponse())
        #expect(unknown.error?.kind == .notSupported)

        // Unconfigured category (packer on a viewer+content server) -> .notSupported.
        try client.sendRequest(
            id: 4, method: PluginWire.Method.archiveEntries, value: PluginPayload.Path(path: "/a.mht"))
        let unconfigured = try #require(try await client.readResponse())
        #expect(unconfigured.error?.kind == .notSupported)

        // Oversized reply (> maxFrameLength) fails only request 5; request 6 still succeeds.
        try client.sendRequest(
            id: 5, method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(path: "/big.txt", prefix: Data()))
        let oversized = try #require(try await client.readResponse())
        #expect(oversized.id == 5)
        #expect(oversized.error?.kind == .failed)

        try client.sendRequest(
            id: 6, method: PluginWire.Method.viewerPriority,
            value: PluginPayload.ViewFile(path: "/small.txt", prefix: Data()))
        let followUp = try #require(try await client.readResponse())
        #expect(followUp.id == 6)
        #expect(followUp.error == nil)
        let priority = try PluginWire.decode(
            PluginPayload.ViewPriority.self, from: try #require(followUp.payload))
        #expect(priority.priority == ViewerPriority.preferred.rawValue)
        await client.finish(task)
    }

    @Test("requests run concurrently and fire-and-forget cancel stops the named request")
    func concurrentRequestsAndCancellation() async throws {
        let entered = AsyncSignal()
        let cancelled = AsyncSignal()
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.concurrent",
            displayName: "Concurrent",
            fileSystem: TransportTestFileSystem(listEntered: entered, listCancelled: cancelled)))
        _ = try await client.hello()

        // Start blocked fs.list (id 2), wait until it is suspended.
        try client.sendRequest(id: 2, method: PluginWire.Method.list, value: PluginPayload.Path(path: "/blocked"))
        await entered.wait()

        // While id 2 is blocked, fs.stat (id 3) replies immediately.
        try client.sendRequest(id: 3, method: PluginWire.Method.stat, value: PluginPayload.Path(path: "/fast.txt"))
        let statReply = try #require(try await client.readResponse())
        #expect(statReply.id == 3)
        #expect(statReply.error == nil)

        // Fire-and-forget cancel (id 4) stops id 2 with .cancelled and emits no reply for id 4.
        try client.sendRequest(id: 4, method: PluginWire.Method.cancel, value: PluginPayload.Cancel(id: 2))
        let cancelOutcome = try #require(try await client.readResponse())
        #expect(cancelOutcome.id == 2)
        #expect(cancelOutcome.error?.kind == .cancelled)
        #expect(cancelOutcome.isFinal)
        await cancelled.wait()

        // Follow-up request (id 5) proves no reply was emitted for id 4 and server stayed healthy.
        try client.sendRequest(id: 5, method: PluginWire.Method.stat, value: PluginPayload.Path(path: "/after.txt"))
        let afterReply = try #require(try await client.readResponse())
        #expect(afterReply.id == 5)
        #expect(afterReply.error == nil)
        await client.finish(task)
    }

    @Test("end of input cancels in-flight work, cleans up leaked handles, and disconnects")
    func endOfInputCancelsInFlightCleansUpHandlesAndDisconnects() async throws {
        let entered = AsyncSignal()
        let cancelled = AsyncSignal()
        let readClosed = AsyncSignal()
        let writeAborted = AsyncSignal()
        let disconnected = AsyncSignal()

        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.eof",
            displayName: "EOF",
            fileSystem: TransportTestFileSystem(
                listEntered: entered,
                listCancelled: cancelled,
                readClosed: readClosed,
                writeAborted: writeAborted,
                disconnected: disconnected)))
        _ = try await client.hello()

        try client.sendRequest(
            id: 2, method: PluginWire.Method.openRead, value: PluginPayload.OpenRead(path: "/a", offset: 0))
        _ = try #require(try await client.readResponse())
        try client.sendRequest(
            id: 3, method: PluginWire.Method.openWrite, value: PluginPayload.OpenWrite(path: "/b"))
        _ = try #require(try await client.readResponse())
        try client.sendRequest(id: 4, method: PluginWire.Method.list, value: PluginPayload.Path(path: "/blocked"))
        await entered.wait()

        // Close stdin (EOF): server cancels in-flight list, closes read, aborts write, disconnects.
        await client.finish(task)
        #expect(cancelled.isSignaled)
        #expect(readClosed.isSignaled)
        #expect(writeAborted.isSignaled)
        #expect(disconnected.isSignaled)
    }

    @Test("truncated header or zero-length frame exits cleanly")
    func truncatedFrameExitsCleanly() async throws {
        for badBytes in [Data([0x00, 0x00]), Data([0x00, 0x00, 0x00, 0x00])] {
            let client = PipeClient()
            let task = client.start(PluginServer(
                id: "com.example.bad",
                displayName: "Bad",
                content: SimpleContentProvider()))
            try client.sendRaw(badBytes)
            await client.finish(task)
        }
    }
}
