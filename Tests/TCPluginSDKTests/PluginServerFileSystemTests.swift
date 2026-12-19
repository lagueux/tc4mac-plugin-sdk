import Foundation
import Synchronization
import TCPluginSDK
import Testing

private actor InMemoryFSState {
    var files: [String: Data] = ["/data.bin": Data("0123456789ABCDEF".utf8)]
    var directories: Set<String> = ["/", "/multi", "/empty"]
    var probeStates: [String: PluginDestinationState] = [
        "/absent": .absent,
        "/exists": .exists,
        "/resumable": .existsResumable(offset: 42),
        "/unknown": .unknown
    ]
    var failNextCommit = false
    var connectCount = 0
    var disconnected = false
    var lastReadMaxBytes: Int?
    var abortedCount = 0

    func recordConnect() { connectCount += 1 }
    func recordDisconnect() { disconnected = true }
    func recordReadMax(_ maxBytes: Int) { lastReadMaxBytes = maxBytes }
    func recordAbort() { abortedCount += 1 }
    func setFailNextCommit(_ value: Bool) { failNextCommit = value }
    func consumeFailCommit() -> Bool {
        defer { failNextCommit = false }
        return failNextCommit
    }

    func setFile(_ path: String, data: Data) { files[path] = data }
    func file(_ path: String) -> Data? { files[path] }
    func makeDirectory(_ path: String) throws {
        guard !directories.contains(path) else { throw PluginError.alreadyExists(path) }
        directories.insert(path)
    }
    func delete(_ path: String, isDirectory: Bool) throws {
        if isDirectory {
            guard directories.remove(path) != nil else { throw PluginError.notFound(path) }
        } else {
            guard files.removeValue(forKey: path) != nil else { throw PluginError.notFound(path) }
        }
    }
    func rename(_ path: String, to newPath: String, copy: Bool) throws {
        guard let data = files[path] else { throw PluginError.notFound(path) }
        files[newPath] = data
        if !copy { files[path] = nil }
    }
    func probe(_ path: String) -> PluginDestinationState {
        probeStates[path] ?? .unknown
    }
}

private actor ShortChunkReadStream: PluginReadStream {
    private let data: Data
    private var offset: Int
    private let state: InMemoryFSState

    init(data: Data, offset: Int, state: InMemoryFSState) {
        self.data = data
        self.offset = min(offset, data.count)
        self.state = state
    }

    func read(upTo maxBytes: Int) async throws -> Data {
        await state.recordReadMax(maxBytes)
        let take = min(maxBytes, 3, data.count - offset)
        guard take > 0 else { return Data() }
        let chunk = Data(data[offset..<(offset + take)])
        offset += take
        return chunk
    }

    func close() async {}
}

private actor StagedWriteStream: PluginWriteStream {
    private let path: String
    private var buffer: Data
    private let state: InMemoryFSState

    init(path: String, initial: Data, state: InMemoryFSState) {
        self.path = path
        self.buffer = initial
        self.state = state
    }

    func write(_ data: Data) async throws {
        buffer.append(data)
    }

    func commit() async throws {
        if await state.consumeFailCommit() {
            throw PluginError.failed("disk full")
        }
        await state.setFile(path, data: buffer)
    }

    func abort() async {
        await state.recordAbort()
    }
}

private struct FullTestFileSystem:
    WritableFileSystemPlugin, DeletableFileSystemPlugin, DirectoryCreatingFileSystemPlugin,
    RenamableFileSystemPlugin, ResumableFileSystemPlugin {
    let state: InMemoryFSState

    func connect(services: PluginHostServices) async throws {
        await state.recordConnect()
    }

    func disconnect() async {
        await state.recordDisconnect()
    }

    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        AsyncThrowingStream { continuation in
            switch path {
            case "/multi":
                continuation.yield([
                    PluginPayload.Entry(name: "a.txt", isDirectory: false, size: 1),
                    PluginPayload.Entry(name: "b.txt", isDirectory: false, size: 2)
                ])
                continuation.yield([
                    PluginPayload.Entry(name: "c.txt", isDirectory: false, size: 3)
                ])
                continuation.finish()
            case "/empty":
                continuation.finish()
            default:
                continuation.finish(throwing: PluginError.notFound(path))
            }
        }
    }

    func stat(_ path: String) async throws -> PluginPayload.Entry {
        if let data = await state.file(path) {
            return PluginPayload.Entry(
                name: (path as NSString).lastPathComponent, isDirectory: false, size: Int64(data.count))
        }
        if await state.directories.contains(path) {
            return PluginPayload.Entry(name: (path as NSString).lastPathComponent, isDirectory: true)
        }
        throw PluginError.notFound(path)
    }

    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        guard let data = await state.file(path) else { throw PluginError.notFound(path) }
        return ShortChunkReadStream(data: data, offset: Int(offset), state: state)
    }

    func openWrite(_ path: String, resumeAt: UInt64?) async throws -> any PluginWriteStream {
        let prefix: Data
        if let resumeAt, let existing = await state.file(path) {
            prefix = Data(existing.prefix(Int(resumeAt)))
        } else {
            prefix = Data()
        }
        return StagedWriteStream(path: path, initial: prefix, state: state)
    }

    func makeDirectory(_ path: String) async throws {
        try await state.makeDirectory(path)
    }

    func delete(_ path: String, isDirectory: Bool) async throws {
        try await state.delete(path, isDirectory: isDirectory)
    }

    func rename(_ path: String, to newPath: String, copy: Bool) async throws {
        try await state.rename(path, to: newPath, copy: copy)
    }

    func probe(_ path: String) async throws -> PluginDestinationState {
        await state.probe(path)
    }
}

private final class GatedWriteStream: PluginWriteStream {
    let writeEntered: AsyncSignal
    let releaseWrite: AsyncSignal
    let events = Mutex<[String]>([])

    init(writeEntered: AsyncSignal, releaseWrite: AsyncSignal) {
        self.writeEntered = writeEntered
        self.releaseWrite = releaseWrite
    }

    func write(_ data: Data) async throws {
        events.withLock { $0.append("write-start") }
        writeEntered.signal()
        await releaseWrite.wait()
        events.withLock { $0.append("write-end") }
    }

    func commit() async throws {}

    func abort() async {
        events.withLock { $0.append("abort-start") }
    }
}

private struct GatedWriteFileSystem: WritableFileSystemPlugin {
    let stream: GatedWriteStream

    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func stat(_ path: String) async throws -> PluginPayload.Entry {
        throw PluginError.notFound(path)
    }

    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        throw PluginError.notFound(path)
    }

    func openWrite(_ path: String, resumeAt: UInt64?) async throws -> any PluginWriteStream {
        stream
    }
}

private final class ReadOnlyOnlyFileSystem: FileSystemPlugin {
    let connectCount = Mutex(0)

    func connect(services: PluginHostServices) async throws {
        connectCount.withLock { $0 += 1 }
    }

    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func stat(_ path: String) async throws -> PluginPayload.Entry {
        PluginPayload.Entry(name: "ro.txt", isDirectory: false, size: 0)
    }

    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        throw PluginError.notFound(path)
    }
}

private final class ProgressDeleteFileSystem: DeletableFileSystemPlugin {
    private let storedServices = Mutex<PluginHostServices?>(nil)

    func connect(services: PluginHostServices) async throws {
        storedServices.withLock { $0 = services }
    }

    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func stat(_ path: String) async throws -> PluginPayload.Entry {
        throw PluginError.notFound(path)
    }

    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        throw PluginError.notFound(path)
    }

    func delete(_ path: String, isDirectory: Bool) async throws {
        let services = storedServices.withLock { $0 }
        if let progress = services?.progress {
            _ = await progress.report(PluginProgress(source: path, percent: 50))
        }
    }
}

@Suite("PluginServer file-system dispatch and handle serialization", .timeLimit(.minutes(1)))
struct PluginServerFileSystemTests {
    @Test("fs.list streams multiple batches and empty directories")
    func listStreamsMultipleBatchesAndEmptyDirectory() async throws {
        let state = InMemoryFSState()
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.fs", displayName: "FS", fileSystem: FullTestFileSystem(state: state)))
        _ = try await client.hello()

        try client.sendRequest(id: 2, method: PluginWire.Method.list, value: PluginPayload.Path(path: "/multi"))
        let multiFrames = try await client.readAllResponses(for: 2)
        #expect(multiFrames.count >= 2)
        #expect(multiFrames.dropLast().allSatisfy { !$0.isFinal })
        #expect(multiFrames.last?.isFinal == true)
        var names: [String] = []
        for frame in multiFrames {
            if let payload = frame.payload, !payload.isEmpty {
                let batch = try PluginWire.decode(PluginPayload.Entries.self, from: payload)
                names.append(contentsOf: batch.entries.map(\.name))
            }
        }
        #expect(names == ["a.txt", "b.txt", "c.txt"])

        try client.sendRequest(id: 3, method: PluginWire.Method.list, value: PluginPayload.Path(path: "/empty"))
        let emptyFrames = try await client.readAllResponses(for: 3)
        #expect(emptyFrames.count == 1)
        #expect(emptyFrames[0].isFinal)
        let emptyBatch = try PluginWire.decode(
            PluginPayload.Entries.self, from: try #require(emptyFrames[0].payload))
        #expect(emptyBatch.entries.isEmpty)
        await client.finish(task)
    }

    @Test("pull read honours offset, short chunks, maxBytes clamping, EOF, and close")
    func pullReadHonoursOffsetShortChunksAndEOF() async throws {
        let state = InMemoryFSState()
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.fs", displayName: "FS", fileSystem: FullTestFileSystem(state: state)))
        _ = try await client.hello()

        try client.sendRequest(
            id: 2, method: PluginWire.Method.openRead,
            value: PluginPayload.OpenRead(path: "/data.bin", offset: 5))
        let opened = try PluginWire.decode(
            PluginPayload.Handle.self, from: try #require(try await client.readResponse()?.payload))

        // Invalid maxBytes <= 0 -> .failed.
        try client.sendRequest(
            id: 3, method: PluginWire.Method.readChunk,
            value: PluginPayload.ReadChunk(handle: opened.handle, maxBytes: 0))
        let zeroReply = try #require(try await client.readResponse())
        #expect(zeroReply.error?.kind == .failed)

        // Read suffix across 3-byte short chunks until empty EOF.
        var collected = Data()
        var requestID = 4
        while true {
            try client.sendRequest(
                id: requestID, method: PluginWire.Method.readChunk,
                value: PluginPayload.ReadChunk(handle: opened.handle, maxBytes: 4))
            let reply = try #require(try await client.readResponse())
            #expect(reply.error == nil)
            let chunk = try PluginWire.decode(PluginPayload.Chunk.self, from: try #require(reply.payload))
            requestID += 1
            if chunk.data.isEmpty { break }
            collected.append(chunk.data)
        }
        #expect(String(bytes: collected, encoding: .utf8) == "56789ABCDEF")

        // Clamping above maxChunkBytes.
        try client.sendRequest(
            id: requestID, method: PluginWire.Method.readChunk,
            value: PluginPayload.ReadChunk(handle: opened.handle, maxBytes: PluginWire.maxChunkBytes + 500))
        _ = try #require(try await client.readResponse())
        #expect(await state.lastReadMaxBytes == PluginWire.maxChunkBytes)
        requestID += 1

        // Close handle; subsequent readChunk returns .notFound.
        try client.sendRequest(
            id: requestID, method: PluginWire.Method.closeRead, value: opened)
        let closedReply = try #require(try await client.readResponse())
        #expect(closedReply.error == nil)
        requestID += 1

        try client.sendRequest(
            id: requestID, method: PluginWire.Method.readChunk,
            value: PluginPayload.ReadChunk(handle: opened.handle, maxBytes: 4))
        let afterClose = try #require(try await client.readResponse())
        #expect(afterClose.error?.kind == .notFound)
        await client.finish(task)
    }

    @Test("staged write, resume, mutations, probe, and failed commit keep handle for abort")
    func stagedWriteMutationsProbeAndFailedCommit() async throws {
        let state = InMemoryFSState()
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.fs", displayName: "FS", fileSystem: FullTestFileSystem(state: state)))
        _ = try await client.hello()

        // Staged write: invisible until commit.
        try client.sendRequest(
            id: 2, method: PluginWire.Method.openWrite, value: PluginPayload.OpenWrite(path: "/new.txt"))
        let handle = try PluginWire.decode(
            PluginPayload.Handle.self, from: try #require(try await client.readResponse()?.payload))
        try client.sendRequest(
            id: 3, method: PluginWire.Method.writeChunk,
            value: PluginPayload.WriteChunk(handle: handle.handle, data: Data("hello".utf8)))
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.file("/new.txt") == nil)
        try client.sendRequest(id: 4, method: PluginWire.Method.commitWrite, value: handle)
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.file("/new.txt") == Data("hello".utf8))

        // Resumed write (resumeAt: 3) appends to prefix "hel".
        try client.sendRequest(
            id: 5, method: PluginWire.Method.openWrite,
            value: PluginPayload.OpenWrite(path: "/new.txt", resumeAt: 3))
        let resumeHandle = try PluginWire.decode(
            PluginPayload.Handle.self, from: try #require(try await client.readResponse()?.payload))
        try client.sendRequest(
            id: 6, method: PluginWire.Method.writeChunk,
            value: PluginPayload.WriteChunk(handle: resumeHandle.handle, data: Data("p!".utf8)))
        #expect(try await client.readResponse()?.error == nil)
        try client.sendRequest(id: 7, method: PluginWire.Method.commitWrite, value: resumeHandle)
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.file("/new.txt") == Data("help!".utf8))

        // Failing commit leaves handle registered so abortWrite reaches stream.abort().
        await state.setFailNextCommit(true)
        try client.sendRequest(
            id: 8, method: PluginWire.Method.openWrite, value: PluginPayload.OpenWrite(path: "/fail.txt"))
        let failHandle = try PluginWire.decode(
            PluginPayload.Handle.self, from: try #require(try await client.readResponse()?.payload))
        try client.sendRequest(id: 9, method: PluginWire.Method.commitWrite, value: failHandle)
        let failedCommit = try #require(try await client.readResponse())
        #expect(failedCommit.error == PluginWire.ErrorPayload(kind: .failed, detail: "disk full"))
        try client.sendRequest(id: 10, method: PluginWire.Method.abortWrite, value: failHandle)
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.abortedCount == 1)

        // mkdir, rename (copy + move), delete, and probe (all 4 states).
        try client.sendRequest(id: 11, method: PluginWire.Method.makeDirectory, value: PluginPayload.Path(path: "/dir"))
        #expect(try await client.readResponse()?.error == nil)
        try client.sendRequest(
            id: 12, method: PluginWire.Method.rename,
            value: PluginPayload.Rename(path: "/new.txt", newPath: "/dir/copy.txt", copy: true))
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.file("/new.txt") != nil)
        #expect(await state.file("/dir/copy.txt") == Data("help!".utf8))
        try client.sendRequest(
            id: 13, method: PluginWire.Method.rename,
            value: PluginPayload.Rename(path: "/new.txt", newPath: "/dir/moved.txt", copy: false))
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.file("/new.txt") == nil)
        try client.sendRequest(
            id: 14, method: PluginWire.Method.delete,
            value: PluginPayload.Delete(path: "/dir/moved.txt", isDirectory: false))
        #expect(try await client.readResponse()?.error == nil)
        #expect(await state.file("/dir/moved.txt") == nil)

        let probes: [(String, PluginPayload.DestinationState)] = [
            ("/absent", .init(state: "absent")),
            ("/exists", .init(state: "exists")),
            ("/resumable", .init(state: "resumable", offset: 42)),
            ("/unknown", .init(state: "unknown"))
        ]
        for (offset, item) in probes.enumerated() {
            try client.sendRequest(
                id: 20 + offset, method: PluginWire.Method.probe, value: PluginPayload.Path(path: item.0))
            let reply = try #require(try await client.readResponse())
            let decoded = try PluginWire.decode(
                PluginPayload.DestinationState.self, from: try #require(reply.payload))
            #expect(decoded == item.1)
        }
        await client.finish(task)
        #expect(await state.connectCount == 1)
        #expect(await state.disconnected)
    }

    @Test("operations on the same handle serialize so abort waits for in-flight write")
    func perHandleOperationsSerialize() async throws {
        let writeEntered = AsyncSignal()
        let releaseWrite = AsyncSignal()
        let stream = GatedWriteStream(writeEntered: writeEntered, releaseWrite: releaseWrite)
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.serial",
            displayName: "Serial",
            fileSystem: GatedWriteFileSystem(stream: stream)))
        _ = try await client.hello()

        try client.sendRequest(
            id: 2, method: PluginWire.Method.openWrite, value: PluginPayload.OpenWrite(path: "/x"))
        let handle = try PluginWire.decode(
            PluginPayload.Handle.self, from: try #require(try await client.readResponse()?.payload))

        try client.sendRequest(
            id: 3, method: PluginWire.Method.writeChunk,
            value: PluginPayload.WriteChunk(handle: handle.handle, data: Data("abc".utf8)))
        await writeEntered.wait()

        // Send abortWrite while writeChunk is still inside stream.write.
        try client.sendRequest(id: 4, method: PluginWire.Method.abortWrite, value: handle)
        await Task.yield()
        #expect(stream.events.withLock { $0 } == ["write-start"])

        releaseWrite.signal()
        let first = try #require(try await client.readResponse())
        let second = try #require(try await client.readResponse())
        #expect(Set([first.id, second.id]) == [3, 4])
        #expect(first.error == nil)
        #expect(second.error == nil)
        #expect(stream.events.withLock { $0 } == ["write-start", "write-end", "abort-start"])
        await client.finish(task)
    }

    @Test("read-only FileSystemPlugin refuses undeclared write methods with notSupported")
    func readOnlyFileSystemRefusesWriteMethods() async throws {
        let fs = ReadOnlyOnlyFileSystem()
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.ro", displayName: "RO", fileSystem: fs))
        let hello = try await client.hello()
        #expect(hello.fileSystemCapabilities == 0)

        let writeRequests: [(String, Data)] = [
            (PluginWire.Method.openWrite, try PluginWire.encode(PluginPayload.OpenWrite(path: "/a"))),
            (PluginWire.Method.writeChunk, try PluginWire.encode(PluginPayload.WriteChunk(handle: 1, data: Data()))),
            (PluginWire.Method.commitWrite, try PluginWire.encode(PluginPayload.Handle(handle: 1))),
            (PluginWire.Method.abortWrite, try PluginWire.encode(PluginPayload.Handle(handle: 1))),
            (PluginWire.Method.makeDirectory, try PluginWire.encode(PluginPayload.Path(path: "/d"))),
            (PluginWire.Method.delete, try PluginWire.encode(PluginPayload.Delete(path: "/a", isDirectory: false))),
            (PluginWire.Method.rename, try PluginWire.encode(
                PluginPayload.Rename(path: "/a", newPath: "/b", copy: false))),
            (PluginWire.Method.probe, try PluginWire.encode(PluginPayload.Path(path: "/a")))
        ]
        for (index, item) in writeRequests.enumerated() {
            try client.sendRequest(id: 2 + index, method: item.0, payload: item.1)
            let reply = try #require(try await client.readResponse())
            #expect(reply.error?.kind == .notSupported, "method \(item.0) should return notSupported")
        }

        // Read method works and connects once.
        try client.sendRequest(id: 20, method: PluginWire.Method.stat, value: PluginPayload.Path(path: "/ro.txt"))
        let statReply = try #require(try await client.readResponse())
        #expect(statReply.error == nil)
        #expect(fs.connectCount.withLock { $0 } == 1)
        await client.finish(task)
    }

    @Test("file-system connect services route progress keep-alives on long single-reply calls")
    func fileSystemConnectServicesRouteProgressKeepAlives() async throws {
        for servicesMask in [PluginWire.HostServices.singleReplyKeepAlive.rawValue, 0] {
            let client = PipeClient()
            let task = client.start(PluginServer(
                id: "com.example.fsprog", displayName: "FSProg", fileSystem: ProgressDeleteFileSystem()))
            _ = try await client.hello(services: servicesMask)

            try client.sendRequest(
                id: 2, method: PluginWire.Method.delete,
                value: PluginPayload.Delete(path: "/item.bin", isDirectory: false))
            let replies = try await client.readAllResponses(for: 2)
            #expect(replies.last?.error == nil)
            if servicesMask == 0 {
                #expect(replies.count == 1)
            } else {
                #expect(replies.count == 2)
                #expect(!replies[0].isFinal)
                let progress = try PluginWire.decode(
                    PluginPayload.Progress.self, from: try #require(replies[0].payload))
                #expect(progress == PluginPayload.Progress(source: "/item.bin", percent: 50))
            }
            await client.finish(task)
        }
    }
}
