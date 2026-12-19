import Foundation

/// Holds per-run mutable state for a `PluginServer`: negotiated `HostHello`,
/// in-flight request tasks, open pull-transfer handles with per-handle serial
/// lanes, and lazy file-system connection state.
actor PluginServerSession {
    struct InFlightEntry {
        let token: UUID
        let task: Task<Void, Never>
    }

    struct ReadHandleEntry {
        let stream: any PluginReadStream
        var tail: Task<Void, Never>?
    }

    struct WriteHandleEntry {
        let stream: any PluginWriteStream
        var tail: Task<Void, Never>?
    }

    struct LaneLease<Stream: Sendable>: Sendable {
        let stream: Stream
        let previous: Task<Void, Never>?
        let finish: @Sendable () -> Void
    }

    private static let archiveBatchSize = 256

    let server: PluginServer
    let writer: ServerFrameWriter
    var hostHello: PluginWire.HostHello = .legacy
    var inFlight: [Int: InFlightEntry] = [:]
    var readers: [Int: ReadHandleEntry] = [:]
    var writers: [Int: WriteHandleEntry] = [:]
    var nextHandle = 0
    var fsConnected = false
    var connectTask: Task<Void, Error>?

    init(server: PluginServer, writer: ServerFrameWriter) {
        self.server = server
        self.writer = writer
    }

    func handleHello(_ request: PluginWire.Request) async {
        do {
            let decoded: PluginWire.HostHello
            if request.payload.isEmpty {
                decoded = .legacy
            } else {
                decoded = try PluginWire.decode(PluginWire.HostHello.self, from: request.payload)
            }
            hostHello = decoded
            let reply = PluginWire.Hello(
                id: server.id,
                displayName: server.displayName,
                sdkVersion: PluginWire.sdkVersion,
                fileSystemCapabilities: server.fileSystem?.capabilities.rawValue,
                packerCapabilities: server.packer?.capabilities.rawValue,
                packerExtensions: server.packer?.extensions)
            try await writer.sendReply(id: request.id, value: reply)
        } catch {
            await writer.sendError(id: request.id, error: Self.normalizeError(error))
        }
    }

    func handleCancel(_ request: PluginWire.Request) {
        guard let cancel = try? PluginWire.decode(PluginPayload.Cancel.self, from: request.payload)
        else { return }
        inFlight[cancel.id]?.task.cancel()
    }

    func startRequest(_ request: PluginWire.Request) {
        let token = UUID()
        let task = Task {
            await self.execute(request, token: token)
        }
        inFlight[request.id] = InFlightEntry(token: token, task: task)
    }

    func cancelInFlight() {
        for entry in inFlight.values {
            entry.task.cancel()
        }
    }

    func drainAndCleanUp() async {
        cancelInFlight()
        let running = Array(inFlight.values.map(\.task))
        for task in running {
            await task.value
        }
        inFlight.removeAll()

        let remainingReaders = Array(readers.values.map(\.stream))
        readers.removeAll()
        for stream in remainingReaders {
            await stream.close()
        }

        let remainingWriters = Array(writers.values.map(\.stream))
        writers.removeAll()
        for stream in remainingWriters {
            await stream.abort()
        }

        if fsConnected, let fs = server.fileSystem {
            fsConnected = false
            connectTask = nil
            await fs.disconnect()
        }
    }

    func makeServices(requestID: Int?) -> PluginHostServices {
        PluginHostServices(
            hostHello: hostHello,
            progress: WireProgressReporter(requestID: requestID, writer: writer))
    }

    private func removeInFlight(id: Int, token: UUID) {
        if inFlight[id]?.token == token {
            inFlight[id] = nil
        }
    }

    private func execute(_ request: PluginWire.Request, token: UUID) async {
        defer { removeInFlight(id: request.id, token: token) }
        do {
            try await dispatch(request)
        } catch {
            await writer.sendError(id: request.id, error: Self.normalizeError(error))
        }
    }

    private func dispatch(_ request: PluginWire.Request) async throws {
        switch request.method {
        case PluginWire.Method.list, PluginWire.Method.stat,
             PluginWire.Method.openRead, PluginWire.Method.readChunk, PluginWire.Method.closeRead,
             PluginWire.Method.openWrite, PluginWire.Method.writeChunk,
             PluginWire.Method.commitWrite, PluginWire.Method.abortWrite,
             PluginWire.Method.makeDirectory, PluginWire.Method.delete,
             PluginWire.Method.rename, PluginWire.Method.probe:
            try await dispatchFileSystem(request)
        case PluginWire.Method.archiveEntries:
            try await dispatchArchiveEntries(request)
        case PluginWire.Method.archiveExtract:
            try await dispatchArchiveExtract(request)
        case PluginWire.Method.archivePack:
            try await dispatchArchivePack(request)
        case PluginWire.Method.viewerPriority:
            try await dispatchViewerPriority(request)
        case PluginWire.Method.viewerRender:
            try await dispatchViewerRender(request)
        case PluginWire.Method.contentFields:
            try await dispatchContentFields(request)
        case PluginWire.Method.contentValue:
            try await dispatchContentValue(request)
        default:
            throw PluginError.notSupported(request.method)
        }
    }

    // MARK: - Packer

    private func dispatchArchiveEntries(_ request: PluginWire.Request) async throws {
        guard let packer = server.packer else { throw PluginError.notSupported(request.method) }
        let path: PluginPayload.Path = try decode(request)
        var batch: [PluginPayload.ArchiveEntry] = []
        for try await header in packer.entries(in: URL(filePath: path.path)) {
            try Task.checkCancellation()
            batch.append(PluginPayload.ArchiveEntry(
                path: header.path,
                isDirectory: header.isDirectory,
                size: header.size,
                packedSize: header.packedSize,
                modified: header.modified,
                isEncrypted: header.isEncrypted,
                method: header.method))
            if batch.count >= Self.archiveBatchSize {
                try await writer.sendReply(
                    id: request.id, value: PluginPayload.ArchiveEntries(entries: batch), isFinal: false)
                batch.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        try await writer.sendReply(
            id: request.id, value: PluginPayload.ArchiveEntries(entries: batch), isFinal: true)
    }

    private func dispatchArchiveExtract(_ request: PluginWire.Request) async throws {
        guard let packer = server.packer else { throw PluginError.notSupported(request.method) }
        let ask: PluginPayload.Extract = try decode(request)
        let services = makeServices(requestID: request.id)
        try await packer.extract(
            ArchiveEntryHeader(path: ask.entry),
            from: URL(filePath: ask.archive),
            to: URL(filePath: ask.destination),
            services: services)
        try await writer.sendEmpty(id: request.id)
    }

    private func dispatchArchivePack(_ request: PluginWire.Request) async throws {
        guard let writablePacker = server.packer as? any WritablePackerPlugin else {
            throw PluginError.notSupported(request.method)
        }
        let ask: PluginPayload.Pack = try decode(request)
        let files = ask.files.map {
            PackerInputFile(source: URL(filePath: $0.source), pathInArchive: $0.pathInArchive)
        }
        let options = PackerOptions(
            savePaths: ask.savePaths, compressionLevel: ask.compressionLevel)
        let services = makeServices(requestID: request.id)
        try await writablePacker.pack(
            files, into: URL(filePath: ask.archive), options: options, services: services)
        try await writer.sendEmpty(id: request.id)
    }

    // MARK: - Viewer

    private func dispatchViewerPriority(_ request: PluginWire.Request) async throws {
        guard let viewer = server.viewer else { throw PluginError.notSupported(request.method) }
        let ask: PluginPayload.ViewFile = try decode(request)
        let priority = await viewer.priority(forFileAt: URL(filePath: ask.path), prefix: ask.prefix)
        try await writer.sendReply(
            id: request.id, value: PluginPayload.ViewPriority(priority: priority.rawValue))
    }

    private func dispatchViewerRender(_ request: PluginWire.Request) async throws {
        guard let viewer = server.viewer else { throw PluginError.notSupported(request.method) }
        let ask: PluginPayload.ViewFile = try decode(request)
        let services = makeServices(requestID: request.id)
        let rendered = try await viewer.render(
            fileAt: URL(filePath: ask.path),
            options: ViewerOptions(rawValue: ask.options),
            services: services)
        let wireContent: PluginPayload.ViewContent
        switch rendered {
        case .text(let text):
            wireContent = .init(kind: "text", text: text)
        case .html(let html):
            wireContent = .init(kind: "html", text: html)
        case .image(let data):
            wireContent = .init(kind: "image", data: data)
        case .pdf(let data):
            wireContent = .init(kind: "pdf", data: data)
        case .properties(let rows):
            wireContent = .init(
                kind: "properties",
                properties: rows.map {
                    PluginPayload.ViewProperty(group: $0.group, name: $0.name, value: $0.value)
                })
        }
        try await writer.sendReply(id: request.id, value: wireContent)
    }

    // MARK: - Content

    private func dispatchContentFields(_ request: PluginWire.Request) async throws {
        guard let content = server.content else { throw PluginError.notSupported(request.method) }
        let wireFields = content.fields().map {
            PluginPayload.Field(
                id: $0.id.rawValue, displayName: $0.displayName, kind: $0.kind.rawValue)
        }
        try await writer.sendReply(id: request.id, value: PluginPayload.Fields(fields: wireFields))
    }

    private func dispatchContentValue(_ request: PluginWire.Request) async throws {
        guard let content = server.content else { throw PluginError.notSupported(request.method) }
        let ask: PluginPayload.FieldRequest = try decode(request)
        if let value = try await content.value(
            of: FieldID(rawValue: ask.field), forFileAt: URL(filePath: ask.path)) {
            try await writer.sendReply(id: request.id, value: FieldValueDTO(value))
        } else {
            try await writer.sendEmpty(id: request.id)
        }
    }

    // MARK: - Helpers

    func decode<T: Decodable>(_ request: PluginWire.Request) throws -> T {
        try PluginWire.decode(T.self, from: request.payload)
    }

    static func normalizeError(_ error: Error) -> PluginError {
        if error is CancellationError { return .cancelled }
        if let pluginError = error as? PluginError { return pluginError }
        return .failed(String(describing: error))
    }
}
