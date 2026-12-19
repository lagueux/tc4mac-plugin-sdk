import Foundation
import Synchronization
import TCPluginSDK
import Testing

// MARK: - Scripted plugin plumbing

private struct ForeignError: Error, CustomStringConvertible, Sendable {
    let description: String
}

private enum Step: Sendable {
    case enter
    case awaitRelease
    case awaitCancellation
    case yield
    case report(PluginProgress)
    case stopIfDeclined
    case throwCancellationError
    case throwPluginError(PluginError)
    case throwForeign(String)
}

private final class RenderProbe: Sendable {
    struct Snapshot: Sendable {
        var sawProgress: [Bool] = []
        var sawCancellationSupport: [Bool] = []
        var reportResults: [Bool] = []
        var observedCancellation = false
        var renderCalls = 0
    }

    let script: [Step]
    let entered = AsyncSignal()
    let release = AsyncSignal()
    private let state = Mutex(Snapshot())

    init(_ script: [Step] = []) { self.script = script }

    func update(_ body: (inout Snapshot) -> Void) { state.withLock { body(&$0) } }
    var snapshot: Snapshot { state.withLock { $0 } }
}

private func waitUntilCancelled() async {
    let signal = AsyncSignal()
    await withTaskCancellationHandler {
        await signal.wait()
    } onCancel: {
        signal.signal()
    }
}

/// A 3.1 viewer that overrides the services-taking render.
private struct ScriptedViewer: ViewerPlugin {
    let probes: [String: RenderProbe]

    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .preferred }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        Issue.record("a 3-arg conformer was dispatched through the 2-arg render")
        return .text("wrong-path")
    }

    func render(
        fileAt url: URL, options: ViewerOptions, services: PluginHostServices
    ) async throws -> ViewerContent {
        let name = url.lastPathComponent
        guard let probe = probes[name] else { throw PluginError.notFound(name) }
        probe.update {
            $0.renderCalls += 1
            $0.sawProgress.append(services.progress != nil)
            $0.sawCancellationSupport.append(services.supportsCancellation)
        }
        var lastReport: Bool?
        for step in probe.script {
            switch step {
            case .enter:
                probe.entered.signal()
            case .awaitRelease:
                await probe.release.wait()
            case .awaitCancellation:
                await waitUntilCancelled()
                let cancelled = Task.isCancelled
                probe.update { $0.observedCancellation = cancelled }
            case .yield:
                await Task.yield()
            case .report(let progress):
                guard let reporter = services.progress else { continue }
                let accepted = await reporter.report(progress)
                lastReport = accepted
                probe.update { $0.reportResults.append(accepted) }
            case .stopIfDeclined:
                if lastReport == false { throw PluginError.cancelled }
            case .throwCancellationError:
                throw CancellationError()
            case .throwPluginError(let error):
                throw error
            case .throwForeign(let detail):
                throw ForeignError(description: detail)
            }
        }
        return .text("rendered:\(name)")
    }
}

/// A 3.0-shaped viewer: no services-taking render at all.
private struct LegacyViewer: ViewerPlugin {
    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .fallback }
    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        .text("legacy:\(url.lastPathComponent):\(options.rawValue)")
    }
}

/// A 3.0-shaped viewer that honours task cancellation.
private struct LegacyCooperativeViewer: ViewerPlugin {
    let probe: RenderProbe
    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .fallback }
    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        probe.entered.signal()
        await waitUntilCancelled()
        try Task.checkCancellation()
        return .text("unreachable")
    }
}

/// A 3.0-shaped viewer that ignores cancellation (spec: a plugin may).
private struct NonCooperativeViewer: ViewerPlugin {
    let probe: RenderProbe
    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .fallback }
    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        probe.entered.signal()
        await probe.release.wait()
        return .text("ignored-cancel")
    }
}

private struct InterleavePacker: WritablePackerPlugin {
    var extensions: [String] { ["ilv"] }

    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws {
        for _ in 0..<2 {
            _ = await services.progress?.report(PluginProgress(source: "extract:\(entry.path)"))
            await Task.yield()
        }
    }

    func pack(
        _ files: [PackerInputFile], into archive: URL, options: PackerOptions,
        services: PluginHostServices
    ) async throws {
        for _ in 0..<2 {
            _ = await services.progress?.report(
                PluginProgress(source: "pack:\(archive.lastPathComponent)"))
            await Task.yield()
        }
    }
}

private final class RecordingReporter: PluginProgressReporting {
    private let reports = Mutex<[PluginProgress]>([])
    func report(_ progress: PluginProgress) async -> Bool {
        reports.withLock { $0.append(progress) }
        return true
    }
    var count: Int { reports.withLock { $0.count } }
}

// MARK: - Wire helpers

enum AdversarialHelloMode: Sendable, CustomStringConvertible {
    case services(Int)
    case emptyPayload
    case emptyObject

    var keepAlive: Bool {
        if case .services(let mask) = self { return mask & 1 != 0 }
        return false
    }
    var cancellation: Bool {
        if case .services(let mask) = self { return mask & 2 != 0 }
        return false
    }
    var description: String {
        switch self {
        case .services(let mask): "services:\(mask)"
        case .emptyPayload: "empty payload"
        case .emptyObject: "{}"
        }
    }
}

private func open(
    viewer: any ViewerPlugin, packer: (any PackerPlugin)? = nil, hello mode: AdversarialHelloMode
) async throws -> (PipeClient, Task<Void, Never>) {
    let client = PipeClient()
    let task = client.start(PluginServer(
        id: "com.example.adversarial", displayName: "Adversarial",
        packer: packer, viewer: viewer))
    switch mode {
    case .services(let mask):
        _ = try await client.hello(services: mask)
    case .emptyPayload, .emptyObject:
        let payload = if case .emptyObject = mode { Data("{}".utf8) } else { Data() }
        try client.sendRequest(id: 1, method: PluginWire.Method.hello, payload: payload)
        let reply = try #require(try await client.readResponse())
        #expect(reply.id == 1)
        #expect(reply.error == nil)
    }
    return (client, task)
}

private func render(_ client: PipeClient, id: Int, file: String, options: Int = 0) throws {
    try client.sendRequest(
        id: id, method: PluginWire.Method.viewerRender,
        value: PluginPayload.ViewFile(path: "/tmp/\(file)", prefix: Data(), options: options))
}

private func cancel(_ client: PipeClient, envelope: Int, target: Int) throws {
    try client.sendRequest(
        id: envelope, method: PluginWire.Method.cancel, value: PluginPayload.Cancel(id: target))
}

/// Reads frames, grouped by id, until every id in `ids` has its final frame.
private func collect(
    _ client: PipeClient, untilFinal ids: Set<Int>,
    into frames: inout [Int: [PluginWire.Response]]
) async throws {
    var pending = ids
    while !pending.isEmpty, let frame = try await client.readResponse() {
        frames[frame.id, default: []].append(frame)
        if frame.isFinal { pending.remove(frame.id) }
    }
    #expect(pending.isEmpty, "stream ended before finals for \(pending)")
}

private func collect(
    _ client: PipeClient, untilFinal ids: Set<Int>
) async throws -> [Int: [PluginWire.Response]] {
    var frames: [Int: [PluginWire.Response]] = [:]
    try await collect(client, untilFinal: ids, into: &frames)
    return frames
}

private func keepAlives(_ frames: [PluginWire.Response]) throws -> [PluginPayload.Progress] {
    try frames.filter { !$0.isFinal }.map { frame in
        #expect(frame.error == nil)
        guard let payload = frame.payload, !payload.isEmpty else {
            return PluginPayload.Progress()
        }
        return try PluginWire.decode(PluginPayload.Progress.self, from: payload)
    }
}

private func finals(_ frames: [PluginWire.Response]) -> [PluginWire.Response] {
    frames.filter(\.isFinal)
}

private func expectText(_ frames: [PluginWire.Response]?, _ text: String) throws {
    let final = try #require(finals(frames ?? []).last)
    #expect(final.error == nil)
    let content = try PluginWire.decode(
        PluginPayload.ViewContent.self, from: try #require(final.payload))
    #expect(content.kind == "text")
    #expect(content.text == text)
}

private func expectCancelled(_ frames: [PluginWire.Response]?) {
    let closing = finals(frames ?? [])
    #expect(closing.count == 1)
    #expect(closing.first?.error == PluginWire.ErrorPayload(kind: .cancelled, detail: ""))
    #expect(closing.first?.payload == nil || closing.first?.payload?.isEmpty == true)
}

private func renderGeneric<V: ViewerPlugin>(
    _ viewer: V, _ url: URL, services: PluginHostServices
) async throws -> ViewerContent {
    try await viewer.render(fileAt: url, options: [.wrapText], services: services)
}

// MARK: - Suite

@Suite("viewer.render keep-alives: adversarial (SDK 3.1)", .timeLimit(.minutes(1)))
struct ViewerRenderKeepAliveAdversarialTests {

    // A-01, A-02
    @Test("wire versions and PluginProgress.source stay frozen")
    func wireInvariantsUnchanged() {
        #expect(PluginWire.sdkVersion == 2)
        #expect(PluginWire.minimumSDKVersion == 2)
        let sourcePath: WritableKeyPath<PluginProgress, String> = \.source
        #expect(PluginProgress(source: "s")[keyPath: sourcePath] == "s")
    }

    // A-09 (value level)
    @Test("PluginHostServices ignores unknown bits", arguments: [0, 1, 2, 3, 256, 257, 258, 259, 1 << 30 | 3, -1])
    func hostServicesBitmask(mask: Int) throws {
        let services = PluginHostServices(
            hostHello: PluginWire.HostHello(hostVersion: "1.0", services: mask),
            progress: RecordingReporter())
        #expect((services.progress != nil) == (mask & 1 != 0))
        #expect(services.supportsCancellation == (mask & 2 != 0))
        if mask & 1 == 0 {
            #expect(throws: PluginError.self) { try services.require(.singleReplyKeepAlive) }
        }
        #expect(PluginHostServices.none.progress == nil)
        #expect(!PluginHostServices.none.supportsCancellation)
    }

    // A-10
    @Test("a 2-arg-only conformer forwards through direct, existential and generic calls")
    func legacyConformerForwardsEverywhere() async throws {
        let url = URL(filePath: "/tmp/old.doc")
        let expected = ViewerContent.text("legacy:old.doc:1")
        let reporter = RecordingReporter()
        let granted = PluginHostServices(
            hostHello: PluginWire.HostHello(hostVersion: "1.0", services: 3), progress: reporter)
        let concrete = LegacyViewer()
        let existential: any ViewerPlugin = concrete
        for services in [PluginHostServices.none, granted] {
            #expect(try await concrete.render(fileAt: url, options: [.wrapText], services: services) == expected)
            #expect(try await existential.render(fileAt: url, options: [.wrapText], services: services) == expected)
            #expect(try await renderGeneric(concrete, url, services: services) == expected)
        }
        #expect(try await concrete.render(fileAt: url, options: [.wrapText]) == expected)
        #expect(reporter.count == 0)
    }

    // A-12, A-13
    @Test("a 3-arg override is a protocol requirement: existential and generic calls reach it")
    func overrideReachedThroughExistentialAndGeneric() async throws {
        let probe = RenderProbe()
        let viewer = ScriptedViewer(probes: ["new.doc": probe])
        let existential: any ViewerPlugin = viewer
        let url = URL(filePath: "/tmp/new.doc")
        #expect(try await existential.render(fileAt: url, options: [], services: .none) == .text("rendered:new.doc"))
        #expect(try await renderGeneric(viewer, url, services: .none) == .text("rendered:new.doc"))
        #expect(try await viewer.render(fileAt: url, options: [], services: .none) == .text("rendered:new.doc"))
        #expect(probe.snapshot.renderCalls == 3)
        #expect(probe.snapshot.sawProgress == [false, false, false])
    }

    // A-03 … A-09 over the wire
    @Test("keep-alives follow the negotiated services bitmask", arguments: [
        AdversarialHelloMode.emptyPayload, .emptyObject, .services(0), .services(1), .services(2),
        .services(3), .services(1 | 256), .services(2 | 256), .services(3 | 1 << 30)
    ])
    func keepAliveGatingMatrix(mode: AdversarialHelloMode) async throws {
        let probe = RenderProbe([
            .report(PluginProgress(source: "one", percent: 10)),
            .report(PluginProgress(source: "two", percent: 50)),
            .report(PluginProgress(source: "three", percent: 90))
        ])
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["m.doc": probe]), hello: mode)
        try render(client, id: 2, file: "m.doc")
        let frames = try await collect(client, untilFinal: [2])
        let alive = try keepAlives(frames[2] ?? [])
        if mode.keepAlive {
            #expect(alive.map(\.source) == ["one", "two", "three"])
            #expect(alive.map(\.percent) == [10, 50, 90])
            #expect(probe.snapshot.reportResults == [true, true, true])
        } else {
            #expect(alive.isEmpty)
            #expect(probe.snapshot.reportResults.isEmpty)
        }
        #expect(probe.snapshot.sawProgress == [mode.keepAlive])
        #expect(probe.snapshot.sawCancellationSupport == [mode.cancellation])
        try expectText(frames[2], "rendered:m.doc")
        await client.finish(task)
    }

    // A-14
    @Test("boundary progress values round-trip on the exact request id in order")
    func boundaryProgressRoundTrip() async throws {
        let values: [PluginProgress] = [
            PluginProgress(source: ""),
            PluginProgress(source: "📄 résumé/日本語/עברית.pdf", destination: "→ ünïcödé"),
            PluginProgress(source: "p0", percent: 0),
            PluginProgress(source: "p100", percent: 100),
            PluginProgress(source: "neg", bytesTransferred: -1, totalBytes: -1, percent: -1),
            PluginProgress(source: "over", percent: 101),
            PluginProgress(source: "max", bytesTransferred: Int64.max, totalBytes: Int64.max),
            PluginProgress(source: "zero-total", bytesTransferred: 0, totalBytes: 0)
        ]
        let probe = RenderProbe(values.map(Step.report))
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["b.doc": probe]), hello: .services(1))
        try render(client, id: 7, file: "b.doc")
        let frames = try await collect(client, untilFinal: [7])
        #expect(frames.keys.sorted() == [7])
        let alive = try keepAlives(frames[7] ?? [])
        try #require(alive.count == values.count)
        for (got, sent) in zip(alive, values) {
            #expect((got.source ?? "") == sent.source)
            #expect(got.destination == sent.destination)
            #expect(got.bytesTransferred == sent.bytesTransferred)
            #expect(got.totalBytes == sent.totalBytes)
            #expect(got.percent == sent.percent)
        }
        try expectText(frames[7], "rendered:b.doc")
        await client.finish(task)
    }

    // A-15
    @Test("cancel before the first report: every later report is declined, no keep-alive leaks")
    func cancelBeforeFirstReport() async throws {
        let probe = RenderProbe([
            .enter, .awaitCancellation,
            .report(PluginProgress(source: "late-1")),
            .report(PluginProgress(source: "late-2")),
            .stopIfDeclined
        ])
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["c.doc": probe]), hello: .services(3))
        try render(client, id: 2, file: "c.doc")
        await probe.entered.wait()
        try cancel(client, envelope: 100, target: 2)
        let frames = try await collect(client, untilFinal: [2])
        #expect(try keepAlives(frames[2] ?? []).isEmpty)
        expectCancelled(frames[2])
        #expect(probe.snapshot.observedCancellation)
        #expect(probe.snapshot.reportResults == [false, false])
        await client.finish(task)
    }

    // A-07, A-16
    @Test("services 2: no progress reporter, yet a wire cancel still cancels the render")
    func cancellationOnlyHost() async throws {
        let probe = RenderProbe([
            .enter, .report(PluginProgress(source: "never-sent")), .awaitCancellation,
            .throwCancellationError
        ])
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["s2.doc": probe]), hello: .services(2))
        try render(client, id: 2, file: "s2.doc")
        await probe.entered.wait()
        try cancel(client, envelope: 100, target: 2)
        let frames = try await collect(client, untilFinal: [2])
        #expect(try keepAlives(frames[2] ?? []).isEmpty)
        expectCancelled(frames[2])
        #expect(probe.snapshot.sawProgress == [false])
        #expect(probe.snapshot.sawCancellationSupport == [true])
        #expect(probe.snapshot.observedCancellation)
        await client.finish(task)
    }

    // A-17
    @Test("cancel mid-render: one keep-alive, then a single cancelled final")
    func cancelMidRender() async throws {
        let probe = RenderProbe([
            .report(PluginProgress(source: "before", percent: 25)), .enter, .awaitCancellation,
            .report(PluginProgress(source: "after")), .stopIfDeclined
        ])
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["mid.doc": probe]), hello: .services(3))
        try render(client, id: 2, file: "mid.doc")
        await probe.entered.wait()
        try cancel(client, envelope: 100, target: 2)
        let frames = try await collect(client, untilFinal: [2])
        #expect(try keepAlives(frames[2] ?? []).map(\.source) == ["before"])
        expectCancelled(frames[2])
        #expect(probe.snapshot.reportResults == [true, false])
        await client.finish(task)
    }

    // A-18, A-26
    @Test("duplicate, unknown and stale cancels hit only their target; the sibling completes")
    func duplicateUnknownAndStaleCancels() async throws {
        let victim = RenderProbe([
            .report(PluginProgress(source: "victim")), .enter, .awaitCancellation, .stopIfDeclined,
            .report(PluginProgress(source: "victim-late")), .stopIfDeclined
        ])
        let sibling = RenderProbe([
            .report(PluginProgress(source: "sibling-1")), .enter, .awaitRelease,
            .report(PluginProgress(source: "sibling-2"))
        ])
        let fresh = RenderProbe([.report(PluginProgress(source: "fresh"))])
        let viewer = ScriptedViewer(probes: ["v.doc": victim, "s.doc": sibling, "f.doc": fresh])
        let (client, task) = try await open(viewer: viewer, hello: .services(3))
        try render(client, id: 2, file: "v.doc")
        try render(client, id: 3, file: "s.doc")
        await victim.entered.wait()
        await sibling.entered.wait()

        try cancel(client, envelope: 100, target: 99)
        try cancel(client, envelope: 101, target: 1)
        try cancel(client, envelope: 102, target: 2)
        try cancel(client, envelope: 103, target: 2)
        var frames = try await collect(client, untilFinal: [2])
        expectCancelled(frames[2])
        #expect(!sibling.snapshot.observedCancellation)

        sibling.release.signal()
        try await collect(client, untilFinal: [3], into: &frames)
        #expect(try keepAlives(frames[3] ?? []).map(\.source) == ["sibling-1", "sibling-2"])
        try expectText(frames[3], "rendered:s.doc")

        try cancel(client, envelope: 104, target: 2)
        try render(client, id: 4, file: "f.doc")
        try await collect(client, untilFinal: [4], into: &frames)
        try expectText(frames[4], "rendered:f.doc")
        #expect(finals(frames[2] ?? []).count == 1, "a stale cancel produced a second final")
        #expect(try keepAlives(frames[2] ?? []).map(\.source) == ["victim"])
        await client.finish(task)
    }

    // A-19
    @Test("a malformed cancel payload does not close the connection")
    func malformedCancelIsIgnored() async throws {
        let probe = RenderProbe([.report(PluginProgress(source: "ok"))])
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["ok.doc": probe]), hello: .services(3))
        try client.sendRequest(id: 100, method: PluginWire.Method.cancel, payload: Data("not json".utf8))
        try render(client, id: 2, file: "ok.doc")
        let frames = try await collect(client, untilFinal: [2])
        try expectText(frames[2], "rendered:ok.doc")
        await client.finish(task)
    }

    // A-20
    @Test("render errors map to the wire error kinds after a keep-alive")
    func errorMapping() async throws {
        let cases: [(String, Step, PluginErrorKind, String?)] = [
            ("ce.doc", .throwCancellationError, .cancelled, ""),
            ("pc.doc", .throwPluginError(.cancelled), .cancelled, ""),
            ("fl.doc", .throwPluginError(.failed("boom")), .failed, "boom"),
            ("ns.doc", .throwPluginError(.notSupported("nope")), .notSupported, "nope"),
            ("nf.doc", .throwPluginError(.notFound("gone")), .notFound, "gone"),
            ("fe.doc", .throwForeign("foreign-boom"), .failed, nil)
        ]
        var probes: [String: RenderProbe] = [:]
        for (name, failure, _, _) in cases {
            probes[name] = RenderProbe([.report(PluginProgress(source: name)), failure])
        }
        let (client, task) = try await open(viewer: ScriptedViewer(probes: probes), hello: .services(3))
        for (offset, (name, _, kind, detail)) in cases.enumerated() {
            let id = 10 + offset
            try render(client, id: id, file: name)
            let frames = try await collect(client, untilFinal: [id])
            #expect(try keepAlives(frames[id] ?? []).map(\.source) == [name])
            let closing = try #require(finals(frames[id] ?? []).first)
            #expect(closing.error?.kind == kind, "\(name)")
            if let detail {
                #expect(closing.error?.detail == detail, "\(name)")
            } else {
                #expect(closing.error?.detail.contains("foreign-boom") == true)
            }
        }
        await client.finish(task)
    }

    // A-21
    @Test("a plugin that ignores cancel still yields exactly one final frame")
    func nonCooperativeRenderSettlesOnce() async throws {
        let probe = RenderProbe()
        let (client, task) = try await open(viewer: NonCooperativeViewer(probe: probe), hello: .services(3))
        try render(client, id: 2, file: "slow.doc")
        await probe.entered.wait()
        try cancel(client, envelope: 100, target: 2)
        probe.release.signal()
        var frames = try await collect(client, untilFinal: [2])
        let closing = finals(frames[2] ?? [])
        #expect(closing.count == 1)
        let error = closing.first?.error
        #expect(error == nil || error == PluginWire.ErrorPayload(kind: .cancelled, detail: ""))
        #expect(try keepAlives(frames[2] ?? []).isEmpty)
        try render(client, id: 3, file: "after.doc")
        try await collect(client, untilFinal: [3], into: &frames)
        #expect(finals(frames[2] ?? []).count == 1)
        await client.finish(task)
    }

    // A-11, A-22
    @Test("legacy 2-arg viewers under services 3: zero keep-alives, clean reply, cooperative cancel")
    func legacyViewerOverFullServices() async throws {
        let (plain, plainTask) = try await open(viewer: LegacyViewer(), hello: .services(3))
        try render(plain, id: 2, file: "l.doc", options: ViewerOptions.quickView.rawValue)
        let plainFrames = try await collect(plain, untilFinal: [2])
        #expect(plainFrames[2]?.count == 1)
        try expectText(plainFrames[2], "legacy:l.doc:16")
        await plain.finish(plainTask)

        let probe = RenderProbe()
        let (coop, coopTask) = try await open(viewer: LegacyCooperativeViewer(probe: probe), hello: .services(3))
        try render(coop, id: 2, file: "lc.doc")
        await probe.entered.wait()
        try cancel(coop, envelope: 100, target: 2)
        let coopFrames = try await collect(coop, untilFinal: [2])
        #expect(try keepAlives(coopFrames[2] ?? []).isEmpty)
        expectCancelled(coopFrames[2])
        await coop.finish(coopTask)
    }

    // A-23
    @Test("end of input cancels and drains an in-flight render")
    func endOfInputDrainsRender() async throws {
        let probe = RenderProbe([.enter, .awaitCancellation, .stopIfDeclined])
        let (client, task) = try await open(viewer: ScriptedViewer(probes: ["eoi.doc": probe]), hello: .services(3))
        try render(client, id: 2, file: "eoi.doc")
        await probe.entered.wait()
        await client.finish(task)
        #expect(probe.snapshot.observedCancellation)
    }

    // A-24
    @Test("eight overlapping renders bind every keep-alive to its own request id")
    func manyOverlappingRendersStayIsolated() async throws {
        let ids = Array(10..<18)
        var probes: [String: RenderProbe] = [:]
        for id in ids {
            let source = "doc-\(id)"
            probes["\(source).x"] = RenderProbe([
                .report(PluginProgress(source: source)), .yield,
                .report(PluginProgress(source: source)), .yield,
                .report(PluginProgress(source: source))
            ])
        }
        let (client, task) = try await open(viewer: ScriptedViewer(probes: probes), hello: .services(3))
        for id in ids { try render(client, id: id, file: "doc-\(id).x") }
        let frames = try await collect(client, untilFinal: Set(ids))
        for id in ids {
            let alive = try keepAlives(frames[id] ?? [])
            #expect(alive.count == 3, "id \(id)")
            #expect(alive.allSatisfy { $0.source == "doc-\(id)" }, "cross-talk on id \(id)")
            try expectText(frames[id], "rendered:doc-\(id).x")
        }
        await client.finish(task)
    }

    // A-25
    @Test("viewer.render interleaved with archive.extract and archive.pack keeps ids apart")
    func renderInterleavedWithPackerCalls() async throws {
        let probe = RenderProbe([
            .report(PluginProgress(source: "viewer:a")), .enter, .awaitRelease,
            .report(PluginProgress(source: "viewer:b"))
        ])
        let (client, task) = try await open(
            viewer: ScriptedViewer(probes: ["mix.doc": probe]), packer: InterleavePacker(),
            hello: .services(3))
        try render(client, id: 2, file: "mix.doc")
        await probe.entered.wait()
        try client.sendRequest(
            id: 3, method: PluginWire.Method.archiveExtract,
            value: PluginPayload.Extract(archive: "/a.ilv", entry: "e.txt", destination: "/tmp/out"))
        try client.sendRequest(
            id: 4, method: PluginWire.Method.archivePack,
            value: PluginPayload.Pack(
                archive: "/tmp/new.ilv",
                files: [PluginPayload.PackInput(source: "/tmp/in.txt", pathInArchive: "in.txt")],
                savePaths: true, compressionLevel: nil))
        var frames = try await collect(client, untilFinal: [3, 4])
        probe.release.signal()
        try await collect(client, untilFinal: [2], into: &frames)

        #expect(try keepAlives(frames[2] ?? []).map(\.source) == ["viewer:a", "viewer:b"])
        #expect(try keepAlives(frames[3] ?? []).map(\.source) == ["extract:e.txt", "extract:e.txt"])
        #expect(try keepAlives(frames[4] ?? []).map(\.source) == ["pack:new.ilv", "pack:new.ilv"])
        #expect(finals(frames[3] ?? []).first?.error == nil)
        #expect(finals(frames[4] ?? []).first?.error == nil)
        try expectText(frames[2], "rendered:mix.doc")
        await client.finish(task)
    }
}
