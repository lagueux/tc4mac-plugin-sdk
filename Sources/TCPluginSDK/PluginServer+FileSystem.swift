import Foundation

extension PluginServerSession {
    func dispatchFileSystem(_ request: PluginWire.Request) async throws {
        guard server.fileSystem != nil else { throw PluginError.notSupported(request.method) }
        switch request.method {
        case PluginWire.Method.list:
            try await dispatchList(request)
        case PluginWire.Method.stat:
            try await dispatchStat(request)
        case PluginWire.Method.openRead:
            try await dispatchOpenRead(request)
        case PluginWire.Method.readChunk:
            try await dispatchReadChunk(request)
        case PluginWire.Method.closeRead:
            try await dispatchCloseRead(request)
        case PluginWire.Method.openWrite:
            try await dispatchOpenWrite(request)
        case PluginWire.Method.writeChunk:
            try await dispatchWriteChunk(request)
        case PluginWire.Method.commitWrite:
            try await dispatchCommitWrite(request)
        case PluginWire.Method.abortWrite:
            try await dispatchAbortWrite(request)
        case PluginWire.Method.makeDirectory:
            try await dispatchMakeDirectory(request)
        case PluginWire.Method.delete:
            try await dispatchDelete(request)
        case PluginWire.Method.rename:
            try await dispatchRename(request)
        case PluginWire.Method.probe:
            try await dispatchProbe(request)
        default:
            throw PluginError.notSupported(request.method)
        }
    }

    /// Connects the file-system plugin lazily on the first `fs.*` request,
    /// single-flight across concurrent callers. Retries if an earlier attempt
    /// threw.
    private func ensureFileSystemConnected() async throws -> any FileSystemPlugin {
        guard let fs = server.fileSystem else {
            throw PluginError.notSupported("fs") // l10n:exempt: diagnostic
        }
        if fsConnected { return fs }
        if let existing = connectTask {
            try await existing.value
            return fs
        }
        let services = makeServices(requestID: nil)
        let task = Task {
            try await fs.connect(services: services)
        }
        connectTask = task
        do {
            try await task.value
            fsConnected = true
            return fs
        } catch {
            connectTask = nil
            throw error
        }
    }

    // MARK: - Read-only core

    private func dispatchList(_ request: PluginWire.Request) async throws {
        let fs = try await ensureFileSystemConnected()
        let path: PluginPayload.Path = try decode(request)
        for try await batch in fs.list(path.path) {
            try Task.checkCancellation()
            guard !batch.isEmpty else { continue }
            try await writer.sendReply(
                id: request.id, value: PluginPayload.Entries(entries: batch), isFinal: false)
        }
        try Task.checkCancellation()
        try await writer.sendReply(
            id: request.id, value: PluginPayload.Entries(entries: []), isFinal: true)
    }

    private func dispatchStat(_ request: PluginWire.Request) async throws {
        let fs = try await ensureFileSystemConnected()
        let path: PluginPayload.Path = try decode(request)
        let entry = try await fs.stat(path.path)
        try await writer.sendReply(id: request.id, value: entry)
    }

    private func dispatchOpenRead(_ request: PluginWire.Request) async throws {
        let fs = try await ensureFileSystemConnected()
        let open: PluginPayload.OpenRead = try decode(request)
        let stream = try await PluginServerRequestContext.$keepAliveRequestID.withValue(request.id) {
            try await fs.openRead(open.path, offset: open.offset)
        }
        nextHandle += 1
        let handle = nextHandle
        readers[handle] = ReadHandleEntry(stream: stream, tail: nil)
        try await writer.sendReply(id: request.id, value: PluginPayload.Handle(handle: handle))
    }

    private func dispatchReadChunk(_ request: PluginWire.Request) async throws {
        let ask: PluginPayload.ReadChunk = try decode(request)
        guard ask.maxBytes > 0 else {
            throw PluginError.failed("readChunk maxBytes must be positive") // l10n:exempt: diagnostic
        }
        let clamped = min(ask.maxBytes, PluginWire.maxChunkBytes)
        let lease = try acquireReadLane(handle: ask.handle)
        defer { lease.finish() }
        if let previous = lease.previous { await previous.value }
        try Task.checkCancellation()
        guard readers[ask.handle] != nil else { throw PluginError.notFound("handle") }
        let data = try await PluginServerRequestContext.$keepAliveRequestID.withValue(request.id) {
            try await lease.stream.read(upTo: clamped)
        }
        try await writer.sendReply(id: request.id, value: PluginPayload.Chunk(data: data))
    }

    private func dispatchCloseRead(_ request: PluginWire.Request) async throws {
        let handle: PluginPayload.Handle = try decode(request)
        if let lease = acquireReadLaneIfPresent(handle: handle.handle) {
            defer { lease.finish() }
            if let previous = lease.previous { await previous.value }
            if let removed = readers.removeValue(forKey: handle.handle) {
                await removed.stream.close()
            }
        }
        try await writer.sendEmpty(id: request.id)
    }

    // MARK: - Capability-gated writes and probe

    private func dispatchOpenWrite(_ request: PluginWire.Request) async throws {
        guard let writable = server.fileSystem as? any WritableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        _ = try await ensureFileSystemConnected()
        let open: PluginPayload.OpenWrite = try decode(request)
        let stream = try await writable.openWrite(open.path, resumeAt: open.resumeAt)
        nextHandle += 1
        let handle = nextHandle
        writers[handle] = WriteHandleEntry(stream: stream, tail: nil)
        try await writer.sendReply(id: request.id, value: PluginPayload.Handle(handle: handle))
    }

    private func dispatchWriteChunk(_ request: PluginWire.Request) async throws {
        guard server.fileSystem is any WritableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        let chunk: PluginPayload.WriteChunk = try decode(request)
        let lease = try acquireWriteLane(handle: chunk.handle)
        defer { lease.finish() }
        if let previous = lease.previous { await previous.value }
        try Task.checkCancellation()
        guard writers[chunk.handle] != nil else { throw PluginError.notFound("handle") }
        try await PluginServerRequestContext.$keepAliveRequestID.withValue(request.id) {
            try await lease.stream.write(chunk.data)
        }
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchCommitWrite(_ request: PluginWire.Request) async throws {
        guard server.fileSystem is any WritableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        let handle: PluginPayload.Handle = try decode(request)
        let lease = try acquireWriteLane(handle: handle.handle)
        defer { lease.finish() }
        if let previous = lease.previous { await previous.value }
        try Task.checkCancellation()
        guard writers[handle.handle] != nil else { throw PluginError.notFound("handle") }
        try await PluginServerRequestContext.$keepAliveRequestID.withValue(request.id) {
            try await lease.stream.commit()
        }
        // Remove only after commit() succeeds: if commit() threw, a subsequent
        // fs.abortWrite must still find the handle and call stream.abort().
        writers[handle.handle] = nil
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchAbortWrite(_ request: PluginWire.Request) async throws {
        guard server.fileSystem is any WritableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        let handle: PluginPayload.Handle = try decode(request)
        if let lease = acquireWriteLaneIfPresent(handle: handle.handle) {
            defer { lease.finish() }
            if let previous = lease.previous { await previous.value }
            if let removed = writers.removeValue(forKey: handle.handle) {
                await removed.stream.abort()
            }
        }
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchMakeDirectory(_ request: PluginWire.Request) async throws {
        guard let creator = server.fileSystem as? any DirectoryCreatingFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        _ = try await ensureFileSystemConnected()
        let path: PluginPayload.Path = try decode(request)
        try await creator.makeDirectory(path.path)
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchDelete(_ request: PluginWire.Request) async throws {
        guard let deletable = server.fileSystem as? any DeletableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        _ = try await ensureFileSystemConnected()
        let ask: PluginPayload.Delete = try decode(request)
        try await PluginServerRequestContext.$keepAliveRequestID.withValue(request.id) {
            try await deletable.delete(ask.path, isDirectory: ask.isDirectory)
        }
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchRename(_ request: PluginWire.Request) async throws {
        guard let renamable = server.fileSystem as? any RenamableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        _ = try await ensureFileSystemConnected()
        let ask: PluginPayload.Rename = try decode(request)
        try await PluginServerRequestContext.$keepAliveRequestID.withValue(request.id) {
            try await renamable.rename(ask.path, to: ask.newPath, copy: ask.copy)
        }
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchProbe(_ request: PluginWire.Request) async throws {
        guard let resumable = server.fileSystem as? any ResumableFileSystemPlugin else {
            throw PluginError.notSupported(request.method)
        }
        _ = try await ensureFileSystemConnected()
        let path: PluginPayload.Path = try decode(request)
        let state = try await resumable.probe(path.path)
        let wireState: PluginPayload.DestinationState
        switch state {
        case .absent:
            wireState = .init(state: "absent")
        case .exists:
            wireState = .init(state: "exists")
        case .existsResumable(let offset):
            wireState = .init(state: "resumable", offset: offset)
        case .unknown:
            wireState = .init(state: "unknown")
        }
        try await writer.sendReply(id: request.id, value: wireState)
    }

    // MARK: - Per-handle FIFO serial lanes

    private func acquireReadLane(handle: Int) throws -> LaneLease<any PluginReadStream> {
        guard let lease = acquireReadLaneIfPresent(handle: handle) else {
            throw PluginError.notFound("handle")
        }
        return lease
    }

    private func acquireReadLaneIfPresent(handle: Int) -> LaneLease<any PluginReadStream>? {
        guard var entry = readers[handle] else { return nil }
        let (doneStream, continuation) = AsyncStream<Void>.makeStream()
        let myDone = Task<Void, Never> {
            for await _ in doneStream {}
        }
        let previous = entry.tail
        entry.tail = myDone
        readers[handle] = entry
        return LaneLease(stream: entry.stream, previous: previous, finish: { continuation.finish() })
    }

    private func acquireWriteLane(handle: Int) throws -> LaneLease<any PluginWriteStream> {
        guard let lease = acquireWriteLaneIfPresent(handle: handle) else {
            throw PluginError.notFound("handle")
        }
        return lease
    }

    private func acquireWriteLaneIfPresent(handle: Int) -> LaneLease<any PluginWriteStream>? {
        guard var entry = writers[handle] else { return nil }
        let (doneStream, continuation) = AsyncStream<Void>.makeStream()
        let myDone = Task<Void, Never> {
            for await _ in doneStream {}
        }
        let previous = entry.tail
        entry.tail = myDone
        writers[handle] = entry
        return LaneLease(stream: entry.stream, previous: previous, finish: { continuation.finish() })
    }
}
