import Foundation
import Testing
@testable import TCPluginSDK

/// A read-only format, like the CHM sample: it lists and extracts, and
/// declares nothing it cannot do.
private struct ReadOnlyPacker: PackerPlugin {
    var extensions: [String] { ["chm"] }

    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(ArchiveEntryHeader(path: "index.htm", size: 120))
            continuation.yield(ArchiveEntryHeader(path: "img", isDirectory: true))
            continuation.yield(ArchiveEntryHeader(path: "img/logo.png", size: 40))
            continuation.finish()
        }
    }

    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws {}
}

/// Records what the host asked for, and reports progress so cancellation can
/// be observed.
private final class WritablePacker: WritablePackerPlugin, @unchecked Sendable {
    var extensions: [String] { ["mht"] }
    var packed: [PackerInputFile] = []
    var abortedAfter: Int?

    func entries(in archive: URL) -> AsyncThrowingStream<ArchiveEntryHeader, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func extract(
        _ entry: ArchiveEntryHeader, from archive: URL, to destination: URL,
        services: PluginHostServices
    ) async throws {}

    func pack(
        _ files: [PackerInputFile], into archive: URL, options: PackerOptions,
        services: PluginHostServices
    ) async throws {
        for (index, file) in files.enumerated() {
            if let progress = services.progress, !(await progress.report(
                PluginProgress(source: file.pathInArchive, percent: index * 100 / files.count))) {
                abortedAfter = index
                throw PluginError.cancelled
            }
            packed.append(file)
        }
    }
}

/// A progress receiver that cancels after a set number of reports — the only
/// way a plugin can be interrupted, by design.
private final class CancellingReporter: PluginProgressReporting, @unchecked Sendable {
    let cancelAfter: Int
    var reports = 0

    init(cancelAfter: Int = .max) { self.cancelAfter = cancelAfter }

    func report(_ progress: PluginProgress) async -> Bool {
        reports += 1
        return reports <= cancelAfter
    }
}

/// Every host service the wire knows, granted.
private func grantedServices(_ reporter: CancellingReporter) -> PluginHostServices {
    PluginHostServices(
        hostHello: PluginWire.HostHello(hostVersion: "1.0", services: 3), progress: reporter)
}

@Suite("Packer plugin contract", .timeLimit(.minutes(5)))
struct PackerPluginContractTests {
    @Test("a format's capabilities follow from the protocols it adopts")
    func derivedCapabilities() {
        #expect(ReadOnlyPacker().capabilities == [])
        #expect(WritablePacker().capabilities == [.create])
        #expect(PackerCapabilities.create.rawValue == 1)
        #expect(PackerCapabilities.allSupported == [.create])
    }

    @Test("entries arrive in storage order, which is decode order for a solid format")
    func listingOrder() async throws {
        var paths: [String] = []
        for try await entry in ReadOnlyPacker().entries(in: URL(filePath: "/tmp/help.chm")) {
            paths.append(entry.path)
        }
        #expect(paths == ["index.htm", "img", "img/logo.png"])
    }

    @Test("packing reports progress and stops the moment the host says cancel")
    func cancellation() async {
        let plugin = WritablePacker()
        // The host cancels after the second report: progress is the only
        // cancellation path a plugin has, exactly as in the Windows API.
        let reporter = CancellingReporter(cancelAfter: 2)
        let files = (1...5).map {
            PackerInputFile(source: URL(filePath: "/tmp/\($0)"), pathInArchive: "\($0).html")
        }
        await #expect(throws: PluginError.cancelled) {
            try await plugin.pack(
                files, into: URL(filePath: "/tmp/page.mht"),
                options: PackerOptions(), services: grantedServices(reporter))
        }
        #expect(plugin.abortedAfter == 2)
        #expect(plugin.packed.count == 2) // nothing added after the cancel
    }

    @Test("a host that granted no progress gets no reports and cannot cancel")
    func noProgressGranted() async throws {
        let plugin = WritablePacker()
        let reporter = CancellingReporter(cancelAfter: 0)
        let files = (1...3).map {
            PackerInputFile(source: URL(filePath: "/tmp/\($0)"), pathInArchive: "\($0).html")
        }
        try await plugin.pack(
            files, into: URL(filePath: "/tmp/page.mht"), options: PackerOptions(),
            services: PluginHostServices(hostHello: PluginWire.HostHello(hostVersion: nil), progress: reporter))
        #expect(plugin.packed.count == 3)
        #expect(reporter.reports == 0)
    }

    @Test("a writable format receives what the pack dialog asked for")
    func packOptions() async throws {
        let plugin = WritablePacker()
        let options = PackerOptions(savePaths: false, compressionLevel: 9)
        try await plugin.pack(
            [PackerInputFile(source: URL(filePath: "/tmp/a.html"), pathInArchive: "a.html")],
            into: URL(filePath: "/tmp/page.mht"), options: options,
            services: grantedServices(CancellingReporter()))
        #expect(plugin.packed.map(\.pathInArchive) == ["a.html"])
        #expect(!options.savePaths)
        #expect(options.compressionLevel == 9)
        // Encoding survives a round trip: capabilities live in a handshake.
        let encoded = try JSONEncoder().encode(plugin.capabilities)
        #expect(try JSONDecoder().decode(PackerCapabilities.self, from: encoded) == plugin.capabilities)
    }
}

/// A read-only file system: the three reading calls and nothing else.
private struct ReadOnlyFileSystem: FileSystemPlugin {
    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func stat(_ path: String) async throws -> PluginPayload.Entry {
        throw PluginError.notFound(path)
    }
    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        throw PluginError.notFound(path)
    }
}

/// A file system that can create folders and rename, and nothing more.
private struct FolderFileSystem: DirectoryCreatingFileSystemPlugin, RenamableFileSystemPlugin {
    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func stat(_ path: String) async throws -> PluginPayload.Entry {
        throw PluginError.notFound(path)
    }
    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        throw PluginError.notFound(path)
    }
    func makeDirectory(_ path: String) async throws {}
    func rename(_ path: String, to newPath: String, copy: Bool) async throws {}
}

@Suite("File-system plugin contract")
struct FileSystemPluginContractTests {
    @Test("a file system's capabilities follow from the protocols it adopts")
    func derivedCapabilities() async throws {
        #expect(ReadOnlyFileSystem().capabilities == [])
        #expect(FolderFileSystem().capabilities == [.makeDirectory, .rename])
        // The session hooks are optional: a plugin without one still runs.
        try await ReadOnlyFileSystem().connect(services: .none)
        await ReadOnlyFileSystem().disconnect()
    }

    @Test("bit positions are the SDK 2 handshake's and never move")
    func bitPositions() {
        #expect(FileSystemPluginCapabilities.allSupported.rawValue == 0b1_1111)
        #expect(FileSystemPluginCapabilities.resume.rawValue == 1 << 4)
        #expect(ViewerOptions.wrapText.rawValue == 1)
        #expect(ViewerOptions.quickView.rawValue == 16)
    }
}

@Suite("Host services follow the handshake")
struct PluginHostServicesTests {
    @Test("a host that granted nothing withholds progress, even when one is offered")
    func nothingGranted() async {
        let reporter = CancellingReporter()
        let services = PluginHostServices(
            hostHello: PluginWire.HostHello(hostVersion: nil), progress: reporter)
        #expect(services.granted == [])
        #expect(services.progress == nil)
        #expect(!services.supportsCancellation)
        #expect(throws: PluginError.self) { try services.require(.singleReplyKeepAlive) }
        #expect(throws: PluginError.self) { try services.require(.requestCancellation) }
        #expect(PluginHostServices.none.progress == nil)
    }

    @Test("keep-alive alone grants progress but not cancellation")
    func keepAliveOnly() async throws {
        let reporter = CancellingReporter(cancelAfter: 0)
        let services = PluginHostServices(
            hostHello: PluginWire.HostHello(hostVersion: "1.0", services: 1), progress: reporter)
        let progress = try #require(services.progress)
        #expect(await progress.report(PluginProgress(source: "a")) == false)
        #expect(reporter.reports == 1)
        #expect(!services.supportsCancellation)
        try services.require(.singleReplyKeepAlive)
        #expect(throws: PluginError.self) { try services.require(.requestCancellation) }
        #expect(throws: PluginError.self) {
            try services.require(PluginWire.HostServices(rawValue: 1 << 7))
        }
    }

    @Test("both services granted, and an unknown bit still refused")
    func bothGranted() throws {
        let services = grantedServices(CancellingReporter())
        #expect(services.progress != nil)
        #expect(services.supportsCancellation)
        try services.require([.singleReplyKeepAlive, .requestCancellation])
        #expect(throws: PluginError.self) {
            try services.require(PluginWire.HostServices(rawValue: 1 << 5))
        }
    }

    @Test("progress granted with nothing to receive it is absent")
    func grantedWithoutReceiver() throws {
        let services = PluginHostServices(granted: [.singleReplyKeepAlive])
        try services.require(.singleReplyKeepAlive)
        #expect(services.progress == nil)
    }
}

/// Converts rather than draws — the tier that covers most viewer plugins.
private struct MarkdownishViewer: ViewerPlugin {
    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority {
        if url.pathExtension.lowercased() == "md" { return .preferred }
        // Sniffing the 8 KB window, like a WLX detect string does.
        if prefix.starts(with: Data("# ".utf8)) { return .fallback }
        return .decline
    }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw PluginError.failed("unreadable")
        }
        return options.contains(.quickView) ? .text(text) : .html("<h1>\(text)</h1>")
    }
}

/// A 3.1-style viewer that reports progress through `services.progress` and
/// stops with `.cancelled` when the host cancels.
private final class ProgressViewer: ViewerPlugin, @unchecked Sendable {
    let steps: Int
    var completedSteps = 0

    init(steps: Int = 4) { self.steps = steps }

    func priority(forFileAt url: URL, prefix: Data) async -> ViewerPriority { .preferred }

    func render(fileAt url: URL, options: ViewerOptions) async throws -> ViewerContent {
        try await render(fileAt: url, options: options, services: .none)
    }

    func render(
        fileAt url: URL, options: ViewerOptions, services: PluginHostServices
    ) async throws -> ViewerContent {
        for step in 1...steps {
            if let progress = services.progress, !(await progress.report(
                PluginProgress(source: url.lastPathComponent, percent: step * 100 / steps))) {
                throw PluginError.cancelled
            }
            completedSteps = step
        }
        return .text("rendered \(completedSteps)")
    }
}

@Suite("Viewer plugin contract")
struct ViewerPluginContractTests {
    @Test("priority decides the winner, and the host can simply take the highest")
    func priorities() async {
        let plugin = MarkdownishViewer()
        let markdown = URL(filePath: "/tmp/readme.md")
        let heading = URL(filePath: "/tmp/unknown.dat")

        #expect(await plugin.priority(forFileAt: markdown, prefix: Data()) == .preferred)
        #expect(await plugin.priority(
            forFileAt: heading, prefix: Data("# Title".utf8)) == .fallback)
        #expect(await plugin.priority(forFileAt: heading, prefix: Data("PK\u{3}\u{4}".utf8))
            == .decline)
        // Comparable, so resolving several plugins is a max(), and force
        // outranks a built-in view.
        #expect(ViewerPriority.decline < .fallback)
        #expect(ViewerPriority.fallback < .preferred)
        #expect(ViewerPriority.preferred < .force)
        #expect([ViewerPriority.fallback, .force, .preferred].max() == .force)
    }

    @Test("rendering returns host-renderable content, and may differ in quick view")
    func rendering() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("note-\(UUID().uuidString).md")
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let plugin = MarkdownishViewer()
        #expect(try await plugin.render(fileAt: url, options: []) == .html("<h1>hello</h1>"))
        // Quick View moves with the cursor, so a cheaper rendering is fair.
        #expect(try await plugin.render(fileAt: url, options: .quickView) == .text("hello"))
    }

    @Test("a render failure is a throw, so Lister keeps its built-in view")
    func renderFailure() async {
        await #expect(throws: PluginError.self) {
            _ = try await MarkdownishViewer().render(
                fileAt: URL(filePath: "/tmp/does-not-exist-\(UUID().uuidString).md"), options: [])
        }
    }

    @Test("properties content carries grouped rows — no drawing code needed")
    func propertiesContent() {
        let content = ViewerContent.properties([
            ViewerProperty(group: "Camera", name: "Model", value: "X100V"),
            ViewerProperty(group: "Camera", name: "ISO", value: "400"),
            ViewerProperty(name: "Size", value: "6240 × 4160")
        ])
        guard case .properties(let rows) = content else {
            Issue.record("expected properties")
            return
        }
        #expect(rows.count == 3)
        #expect(rows.filter { $0.group == "Camera" }.count == 2)
        #expect(rows.last?.group == nil)
    }

    @Test("show options round-trip, and dropped Windows flags are simply absent")
    func options() {
        let options: ViewerOptions = [.wrapText, .quickView]
        #expect(options.contains(.wrapText))
        #expect(options.rawValue == 0b1_0001)
        let encoded = try? JSONEncoder().encode(options)
        let decoded = encoded.flatMap { try? JSONDecoder().decode(ViewerOptions.self, from: $0) }
        #expect(decoded == options)
    }

    @Test("a 3.0 viewer plugin called through any ViewerPlugin forwards render(services:) to render(fileAt:options:)")
    func legacyViewerUsesDefaultServicesForwarding() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-viewer-\(UUID().uuidString).md")
        try Data("compat".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let reporter = CancellingReporter()
        let existential: any ViewerPlugin = MarkdownishViewer()
        let rendered = try await existential.render(
            fileAt: url, options: [], services: grantedServices(reporter))
        #expect(rendered == .html("<h1>compat</h1>"))
        #expect(reporter.reports == 0)
    }

    @Test("a 3.1 viewer plugin called through any ViewerPlugin receives services, reports progress, and stops on cancel")
    func progressiveViewerReceivesServicesAndCancels() async throws {
        let url = URL(filePath: "/tmp/big.doc")

        let cancelling = CancellingReporter(cancelAfter: 2)
        let viewer = ProgressViewer(steps: 5)
        let existential: any ViewerPlugin = viewer
        await #expect(throws: PluginError.cancelled) {
            _ = try await existential.render(
                fileAt: url, options: [], services: grantedServices(cancelling))
        }
        #expect(viewer.completedSteps == 2)
        #expect(cancelling.reports == 3)

        let noProgressViewer = ProgressViewer(steps: 3)
        let noProgressExistential: any ViewerPlugin = noProgressViewer
        let rendered = try await noProgressExistential.render(
            fileAt: url, options: [], services: .none)
        #expect(rendered == .text("rendered 3"))
        #expect(noProgressViewer.completedSteps == 3)
    }
}
