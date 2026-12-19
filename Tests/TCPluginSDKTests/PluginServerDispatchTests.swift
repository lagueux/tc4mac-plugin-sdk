import Foundation
import Synchronization
import TCPluginSDK
import Testing

private struct ProgressPackerStub: WritablePackerPlugin {
    var extensions: [String] { ["stub"] }
    let entryModified = Date(timeIntervalSinceReferenceDate: 757_382_400)

    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error> {
        let modified = entryModified
        return AsyncThrowingStream { continuation in
            continuation.yield(ArchiveEntryHeader(
                path: "secret/file.bin",
                isDirectory: false,
                size: 1024,
                packedSize: 512,
                modified: modified,
                isEncrypted: true,
                method: "AES-256"))
            continuation.finish()
        }
    }

    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws {
        if let progress = services.progress {
            _ = await progress.report(PluginProgress(
                source: entry.path,
                destination: destination.path,
                bytesTransferred: 512,
                totalBytes: 1024,
                percent: 50))
        }
    }

    func pack(
        _ files: [PackerInputFile], into archive: URL, options: PackerOptions,
        services: PluginHostServices
    ) async throws {
        if let progress = services.progress {
            _ = await progress.report(PluginProgress(
                source: files.first?.pathInArchive ?? "none",
                destination: archive.lastPathComponent,
                percent: 100))
        }
    }
}

private struct ReadOnlyPackerStub: PackerPlugin {
    var extensions: [String] { ["roarc"] }

    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(ArchiveEntryHeader(path: "only.txt", size: 4))
            continuation.finish()
        }
    }

    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws {}
}

private final class AllCasesViewerStub: ViewerPlugin {
    let lastPrefix = Mutex(Data())
    let lastOptions = Mutex(ViewerOptions())

    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority {
        lastPrefix.withLock { $0 = prefix }
        switch url.pathExtension {
        case "force": return .force
        case "pref": return .preferred
        case "fb": return .fallback
        default: return .decline
        }
    }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        lastOptions.withLock { $0 = options }
        switch url.lastPathComponent {
        case "t": return .text("plain")
        case "h": return .html("<p>hi</p>")
        case "i": return .image(Data([0x89, 0x50]))
        case "p": return .pdf(Data("%PDF".utf8))
        case "k": return .properties([
            ViewerProperty(group: "Camera", name: "Model", value: "X100V"),
            ViewerProperty(name: "Size", value: "100")
        ])
        default: throw PluginError.failed("unknown fixture")
        }
    }
}

private struct AllCasesContentStub: ContentProvider {
    var providerID: String { "com.example.fields" }
    let sampleDate = Date(timeIntervalSinceReferenceDate: 757_382_400)

    func fields() -> [FieldDescriptor] {
        [
            FieldDescriptor(id: FieldID(rawValue: "f.text"), displayName: "Text", kind: .text),
            FieldDescriptor(id: FieldID(rawValue: "f.num"), displayName: "Num", kind: .number),
            FieldDescriptor(id: FieldID(rawValue: "f.dec"), displayName: "Dec", kind: .decimal),
            FieldDescriptor(id: FieldID(rawValue: "f.bool"), displayName: "Bool", kind: .boolean),
            FieldDescriptor(id: FieldID(rawValue: "f.date"), displayName: "Date", kind: .date)
        ]
    }

    func value(of field: FieldID, forFileAt url: URL) async throws -> FieldValue? {
        if url.lastPathComponent == "nil" { return nil }
        if url.lastPathComponent == "err" { throw PluginError.permissionDenied("locked") }
        switch field.rawValue {
        case "f.text": return .text(url.lastPathComponent)
        case "f.num": return .number(42)
        case "f.dec": return .decimal(12.5, display: "12.5 MP")
        case "f.bool": return .boolean(true)
        case "f.date": return .date(sampleDate)
        default: return nil
        }
    }
}

private final class ProgressViewerStub: ViewerPlugin, @unchecked Sendable {
    let lastServices = Mutex<PluginHostServices?>(nil)
    let entered: AsyncSignal?
    let gate: AsyncSignal?
    let reportAfterCancelResult = Mutex<Bool?>(nil)

    init(entered: AsyncSignal? = nil, gate: AsyncSignal? = nil) {
        self.entered = entered
        self.gate = gate
    }

    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .preferred }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        try await render(fileAt: url, options: options, services: .none)
    }

    func render(
        fileAt url: URL, options: ViewerOptions, services: PluginHostServices
    ) async throws -> ViewerContent {
        lastServices.withLock { $0 = services }
        if let progress = services.progress {
            _ = await progress.report(PluginProgress(
                source: url.lastPathComponent, bytesTransferred: 1, totalBytes: 2, percent: 50))
        }
        entered?.signal()
        if let gate {
            await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                gate.signal()
            }
            if Task.isCancelled {
                if let progress = services.progress {
                    let result = await progress.report(
                        PluginProgress(source: url.lastPathComponent, percent: 90))
                    reportAfterCancelResult.withLock { $0 = result }
                }
                throw PluginError.cancelled
            }
        }
        return .text("rendered \(url.lastPathComponent)")
    }
}

@Suite("PluginServer packer, viewer, and content dispatch", .timeLimit(.minutes(1)))
struct PluginServerDispatchTests {
    @Test("packer preserves all entry fields and gates keep-alives on host services")
    func packerPreservesEntriesAndGatesKeepAlivesOnHostServices() async throws {
        // The MHT pack/entries/extract round trip lives in tc4mac-sample-mht.
        // All 7 ArchiveEntry fields preserved + keep-alive gating (services: 1 vs services: 0).
        for servicesMask in [PluginWire.HostServices.singleReplyKeepAlive.rawValue, 0] {
            let stub = ProgressPackerStub()
            let client = PipeClient()
            let task = client.start(PluginServer(
                id: "com.example.stub", displayName: "Stub", packer: stub))
            _ = try await client.hello(services: servicesMask)

            try client.sendRequest(
                id: 2, method: PluginWire.Method.archiveEntries,
                value: PluginPayload.Path(path: "/fake.stub"))
            let entriesFrames = try await client.readAllResponses(for: 2)
            let entry = try #require(try entriesFrames.flatMap { frame -> [PluginPayload.ArchiveEntry] in
                guard let payload = frame.payload, !payload.isEmpty else { return [] }
                return try PluginWire.decode(PluginPayload.ArchiveEntries.self, from: payload).entries
            }.first)
            #expect(entry == PluginPayload.ArchiveEntry(
                path: "secret/file.bin",
                isDirectory: false,
                size: 1024,
                packedSize: 512,
                modified: stub.entryModified,
                isEncrypted: true,
                method: "AES-256"))

            try client.sendRequest(
                id: 3, method: PluginWire.Method.archiveExtract,
                value: PluginPayload.Extract(archive: "/a.stub", entry: "secret/file.bin", destination: "/tmp/out"))
            let responses = try await client.readAllResponses(for: 3)
            #expect(responses.last?.error == nil)
            if servicesMask == 0 {
                #expect(responses.count == 1)
            } else {
                #expect(responses.count == 2)
                #expect(!responses[0].isFinal)
                let progress = try PluginWire.decode(
                    PluginPayload.Progress.self, from: try #require(responses[0].payload))
                #expect(progress == PluginPayload.Progress(
                    source: "secret/file.bin", destination: "/tmp/out",
                    bytesTransferred: 512, totalBytes: 1024, percent: 50))
            }
            await client.finish(task)
        }
    }

    @Test("read-only PackerPlugin declares no create capability and refuses archive.pack")
    func readOnlyPackerRefusesPack() async throws {
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.roarc", displayName: "ROArc", packer: ReadOnlyPackerStub()))
        let hello = try await client.hello()
        #expect(hello.packerCapabilities == 0)
        #expect(hello.packerExtensions == ["roarc"])

        try client.sendRequest(
            id: 2, method: PluginWire.Method.archivePack,
            value: PluginPayload.Pack(archive: "/out.roarc", files: []))
        let packReply = try #require(try await client.readResponse())
        #expect(packReply.error?.kind == .notSupported)
        await client.finish(task)
    }

    @Test("viewer and content providers dispatch all content kinds, options, nil, and errors")
    func viewerAndContentDispatch() async throws {
        let viewer = AllCasesViewerStub()
        let content = AllCasesContentStub()
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.vc", displayName: "VC", viewer: viewer, content: content))
        _ = try await client.hello()

        // viewer.priority passes prefix and returns raw priority.
        let prefix = Data([0xDE, 0xAD])
        try client.sendRequest(
            id: 2, method: PluginWire.Method.viewerPriority,
            value: PluginPayload.ViewFile(path: "/doc.force", prefix: prefix))
        let prioReply = try #require(try await client.readResponse())
        let prio = try PluginWire.decode(
            PluginPayload.ViewPriority.self, from: try #require(prioReply.payload))
        #expect(prio.priority == ViewerPriority.force.rawValue)
        #expect(viewer.lastPrefix.withLock { $0 } == prefix)

        // viewer.render maps all 5 ViewerContent cases and forwards ViewerOptions.
        struct RenderCase {
            let path: String
            let options: ViewerOptions
            let kind: String
        }
        let expected: [RenderCase] = [
            RenderCase(path: "/t", options: .wrapText, kind: "text"),
            RenderCase(path: "/h", options: .quickView, kind: "html"),
            RenderCase(path: "/i", options: [], kind: "image"),
            RenderCase(path: "/p", options: [], kind: "pdf"),
            RenderCase(path: "/k", options: [.wrapText, .quickView], kind: "properties")
        ]
        for (offset, item) in expected.enumerated() {
            try client.sendRequest(
                id: 10 + offset, method: PluginWire.Method.viewerRender,
                value: PluginPayload.ViewFile(path: item.path, prefix: Data(), options: item.options.rawValue))
            let reply = try #require(try await client.readResponse())
            #expect(reply.error == nil)
            let rendered = try PluginWire.decode(
                PluginPayload.ViewContent.self, from: try #require(reply.payload))
            #expect(rendered.kind == item.kind)
            #expect(viewer.lastOptions.withLock { $0 } == item.options)
            if item.kind == "properties" {
                #expect(rendered.properties?.count == 2)
                #expect(rendered.properties?.first?.group == "Camera")
                #expect(rendered.properties?.last?.group == nil)
            }
        }

        // content.fields returns all descriptors.
        try client.sendRequest(id: 20, method: PluginWire.Method.contentFields, payload: Data("{}".utf8))
        let fieldsReply = try #require(try await client.readResponse())
        let fields = try PluginWire.decode(
            PluginPayload.Fields.self, from: try #require(fieldsReply.payload))
        #expect(fields.fields.map(\.id) == ["f.text", "f.num", "f.dec", "f.bool", "f.date"])

        // content.value returns FieldValueDTO for all kinds, empty payload for nil, error on throw.
        struct ValueCase {
            let field: String
            let path: String
            let expected: FieldValue
        }
        let valueCases: [ValueCase] = [
            ValueCase(field: "f.text", path: "/doc.md", expected: .text("doc.md")),
            ValueCase(field: "f.num", path: "/doc.md", expected: .number(42)),
            ValueCase(field: "f.dec", path: "/doc.md", expected: .decimal(12.5, display: "12.5 MP")),
            ValueCase(field: "f.bool", path: "/doc.md", expected: .boolean(true)),
            ValueCase(field: "f.date", path: "/doc.md", expected: .date(content.sampleDate))
        ]
        for (offset, item) in valueCases.enumerated() {
            try client.sendRequest(
                id: 30 + offset, method: PluginWire.Method.contentValue,
                value: PluginPayload.FieldRequest(field: item.field, path: item.path))
            let reply = try #require(try await client.readResponse())
            let dto = try PluginWire.decode(FieldValueDTO.self, from: try #require(reply.payload))
            #expect(dto.value == item.expected)
        }

        try client.sendRequest(
            id: 40, method: PluginWire.Method.contentValue,
            value: PluginPayload.FieldRequest(field: "f.text", path: "/nil"))
        let nilReply = try #require(try await client.readResponse())
        #expect(nilReply.error == nil)
        #expect(nilReply.payload == nil)

        try client.sendRequest(
            id: 41, method: PluginWire.Method.contentValue,
            value: PluginPayload.FieldRequest(field: "f.text", path: "/err"))
        let errReply = try #require(try await client.readResponse())
        #expect(errReply.error == PluginWire.ErrorPayload(kind: .permissionDenied, detail: "locked"))
        await client.finish(task)
    }

    @Test("viewer.render emits keep-alives only when singleReplyKeepAlive was negotiated")
    func viewerRenderEmitsKeepAlivesOnlyWhenNegotiated() async throws {
        // Negotiated: services = 1 and services = 3 emit keep-alive then final reply.
        for servicesMask in [
            PluginWire.HostServices.singleReplyKeepAlive.rawValue,
            PluginWire.HostServices([.singleReplyKeepAlive, .requestCancellation]).rawValue
        ] {
            let viewer = ProgressViewerStub()
            let client = PipeClient()
            let task = client.start(PluginServer(
                id: "com.example.vprog", displayName: "VProg", viewer: viewer))
            _ = try await client.hello(services: servicesMask)

            try client.sendRequest(
                id: 2, method: PluginWire.Method.viewerRender,
                value: PluginPayload.ViewFile(path: "/doc.bin", prefix: Data()))
            let replies = try await client.readAllResponses(for: 2)
            #expect(replies.count == 2)
            #expect(!replies[0].isFinal)
            #expect(replies[1].isFinal)
            #expect(replies[1].error == nil)
            let progress = try PluginWire.decode(
                PluginPayload.Progress.self, from: try #require(replies[0].payload))
            #expect(progress == PluginPayload.Progress(
                source: "doc.bin", bytesTransferred: 1, totalBytes: 2, percent: 50))
            let content = try PluginWire.decode(
                PluginPayload.ViewContent.self, from: try #require(replies[1].payload))
            #expect(content.kind == "text")
            #expect(content.text == "rendered doc.bin")
            await client.finish(task)
        }

        // Unnegotiated: services = 0 and legacy `{}` withhold progress and emit 0 keep-alives.
        let unnegotiatedPayloads: [Data] = [
            try PluginWire.encode(PluginWire.HostHello(hostVersion: "1.0", services: 0)),
            Data("{}".utf8)
        ]
        for helloPayload in unnegotiatedPayloads {
            let viewer = ProgressViewerStub()
            let client = PipeClient()
            let task = client.start(PluginServer(
                id: "com.example.vnoprog", displayName: "VNoProg", viewer: viewer))
            try client.sendRequest(id: 1, method: PluginWire.Method.hello, payload: helloPayload)
            _ = try #require(try await client.readResponse())

            try client.sendRequest(
                id: 2, method: PluginWire.Method.viewerRender,
                value: PluginPayload.ViewFile(path: "/doc.bin", prefix: Data()))
            let replies = try await client.readAllResponses(for: 2)
            #expect(replies.count == 1)
            #expect(replies[0].isFinal)
            #expect(replies[0].error == nil)
            let seen = try #require(viewer.lastServices.withLock { $0 })
            #expect(seen.progress == nil)
            await client.finish(task)
        }
    }

    @Test("viewer.render honours wire cancel(id), returns false from progress.report, and replies .cancelled")
    func viewerRenderHonoursCancelFrame() async throws {
        let entered = AsyncSignal()
        let gate = AsyncSignal()
        let viewer = ProgressViewerStub(entered: entered, gate: gate)
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.vcancel", displayName: "VCancel", viewer: viewer))
        _ = try await client.hello(services: 3)

        try client.sendRequest(
            id: 2, method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(path: "/slow.doc", prefix: Data()))
        await entered.wait()

        // First frame is the initial keep-alive emitted before blocking on gate.
        let first = try #require(try await client.readResponse())
        #expect(first.id == 2)
        #expect(!first.isFinal)

        // Fire-and-forget cancel(2) cancels the render task; report() after cancel
        // returns false without emitting another keep-alive, then final .cancelled arrives.
        try client.sendRequest(
            id: 3, method: PluginWire.Method.cancel, value: PluginPayload.Cancel(id: 2))
        let terminal = try #require(try await client.readResponse())
        #expect(terminal.id == 2)
        #expect(terminal.isFinal)
        #expect(terminal.error == PluginWire.ErrorPayload(kind: .cancelled, detail: ""))
        #expect(viewer.reportAfterCancelResult.withLock { $0 } == false)
        await client.finish(task)
    }

    @Test("concurrent viewer.render requests bind distinct keep-alive request IDs")
    func concurrentViewerRendersBindDistinctKeepAliveRequestIDs() async throws {
        let gate = AsyncSignal()
        let viewer = ProgressViewerStub(gate: gate)
        let client = PipeClient()
        let task = client.start(PluginServer(
            id: "com.example.vconc", displayName: "VConc", viewer: viewer))
        _ = try await client.hello(services: 3)

        try client.sendRequest(
            id: 2, method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(path: "/first.doc", prefix: Data()))
        try client.sendRequest(
            id: 3, method: PluginWire.Method.viewerRender,
            value: PluginPayload.ViewFile(path: "/second.doc", prefix: Data()))

        let keepAliveA = try #require(try await client.readResponse())
        let keepAliveB = try #require(try await client.readResponse())
        #expect(!keepAliveA.isFinal)
        #expect(!keepAliveB.isFinal)
        let byID = Dictionary(
            uniqueKeysWithValues: [keepAliveA, keepAliveB].map { ($0.id, $0) })
        let prog2 = try PluginWire.decode(
            PluginPayload.Progress.self, from: try #require(byID[2]?.payload))
        let prog3 = try PluginWire.decode(
            PluginPayload.Progress.self, from: try #require(byID[3]?.payload))
        #expect(prog2.source == "first.doc")
        #expect(prog3.source == "second.doc")

        gate.signal()
        let finalA = try #require(try await client.readResponse())
        let finalB = try #require(try await client.readResponse())
        #expect(Set([finalA.id, finalB.id]) == [2, 3])
        #expect(finalA.isFinal && finalB.isFinal)
        await client.finish(task)
    }
}
