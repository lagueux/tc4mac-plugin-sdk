import Foundation
import Testing

@Suite("In-repo sample uses SDK PluginServer instead of its own framing shell")
struct SampleNoFramingShellTests {
    private static let sampleMainURL = URL(filePath: #filePath)
        .deletingLastPathComponent() // TCPluginSDKTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // package root
        .appending(path: "Sources/SamplePluginMemoryFS/main.swift")

    @Test("SamplePluginMemoryFS delegates framing and dispatch to PluginServer")
    func sampleHasNoCustomFramingLoop() throws {
        try #require(
            FileManager.default.fileExists(atPath: Self.sampleMainURL.path),
            "missing \(Self.sampleMainURL.path)")
        let source = try String(contentsOf: Self.sampleMainURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line)
            }
            .joined(separator: "\n")

        let forbiddenMarkers = [
            "PluginWire.frameLength",
            "PluginWire.frame(",
            "FileHandle.standardInput",
            "FileHandle.standardOutput",
            "nextFrame("
        ]
        for marker in forbiddenMarkers {
            #expect(!source.contains(marker), "SamplePluginMemoryFS still contains \(marker)")
        }
        #expect(source.contains("PluginServer("), "SamplePluginMemoryFS does not invoke PluginServer(")
    }
}
