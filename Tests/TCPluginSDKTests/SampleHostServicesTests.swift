import Foundation
import Testing
import TCPluginSDK

/// The shipped sample, run as a real child process over real pipes (the
/// acceptance of lagueux/tc4mac#469): it sends keep-alives only when the host
/// advertises `.singleReplyKeepAlive`, and stops when the host sends `cancel`.
@Suite("Sample plugin uses keep-alive and cancel", .serialized, .timeLimit(.minutes(1)))
struct SampleHostServicesTests {
    /// The sample executable SwiftPM built beside this test bundle.
    private static func sampleExecutable() throws -> URL {
        // The bundle holding this test code sits in SwiftPM's products folder.
        let bundle = Bundle(for: PipeClient.self)
        let url = bundle.bundleURL.deletingLastPathComponent()
            .appending(path: "SamplePluginMemoryFS")
        try #require(FileManager.default.isExecutableFile(atPath: url.path), "missing \(url.path)")
        return url
    }

    private static func openSlow(_ client: PipeClient, id: Int) throws {
        try client.sendRequest(
            id: id, method: PluginWire.Method.openRead,
            value: PluginPayload.OpenRead(path: "/slow.bin"))
    }

    private static func stop(_ client: PipeClient, _ process: Process) {
        client.closeInput()
        process.waitUntilExit()
    }

    @Test("keep-alive frames are sent only when the host grants bit 1")
    func keepAlivesFollowTheGrantedBit() async throws {
        for services in [PluginWire.HostServices.singleReplyKeepAlive.rawValue, 0] {
            let client = PipeClient()
            let process = try client.launch(try Self.sampleExecutable())
            _ = try await client.hello(services: services)

            try Self.openSlow(client, id: 2)
            let replies = try await client.readAllResponses(for: 2)
            let final = try #require(replies.last)
            #expect(final.isFinal)
            #expect(final.error == nil)
            let keepAlives = replies.dropLast()
            if services == 0 {
                #expect(keepAlives.isEmpty)
            } else {
                #expect(keepAlives.count == 20)
                let first = try PluginWire.decode(
                    PluginPayload.Progress.self, from: try #require(keepAlives.first?.payload))
                #expect(first.source == "/slow.bin")
                #expect(keepAlives.allSatisfy { !$0.isFinal })
            }
            Self.stop(client, process)
            #expect(process.terminationStatus == 0)
        }
    }

    @Test("a host cancel stops the slow request and the plugin keeps serving")
    func cancelStopsTheRequest() async throws {
        let client = PipeClient()
        let process = try client.launch(try Self.sampleExecutable())
        _ = try await client.hello(services: 3)

        try Self.openSlow(client, id: 2)
        let firstKeepAlive = try #require(try await client.readResponse())
        #expect(firstKeepAlive.id == 2)
        #expect(!firstKeepAlive.isFinal)

        try client.sendRequest(
            id: 3, method: PluginWire.Method.cancel, value: PluginPayload.Cancel(id: 2))
        let replies = try await client.readAllResponses(for: 2)
        let final = try #require(replies.last)
        #expect(final.isFinal)
        #expect(final.error?.kind == .cancelled)
        // Stopped well before its 20 steps: at most a keep-alive in flight.
        #expect(replies.count <= 3)

        try client.sendRequest(
            id: 4, method: PluginWire.Method.stat, value: PluginPayload.Path(path: "/readme.txt"))
        let stat = try #require(try await client.readAllResponses(for: 4).last)
        #expect(stat.error == nil)
        Self.stop(client, process)
        #expect(process.terminationStatus == 0)
    }
}
