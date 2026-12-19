import Foundation
import Testing
import TCPluginSDK

/// SDK 3 drops what tc4mac removed in its #296 (tc4mac-plugin-sdk refs
/// lagueux/tc4mac#460): the XPC content-provider types and `fs.execute`,
/// which no host ever sent.
@Suite("SDK 3 removes the symbols tc4mac dropped")
struct RemovedSymbolsTests {
    private static let sdkFolder = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/TCPluginSDK")

    @Test("no XPC content provider and no fs.execute method remain in the sources")
    func xpcAndExecuteAreGone() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.sdkFolder.path)
            .filter { $0.hasSuffix(".swift") }
        #expect(!files.isEmpty)
        #expect(!files.contains("ContentProviderXPC.swift"))
        for file in files {
            let text = try String(contentsOf: Self.sdkFolder.appending(path: file), encoding: .utf8)
            for symbol in ["XPCContentProvider", "ContentProviderXPCProtocol", "FieldDescriptorDTO", "\"fs.execute\""] {
                #expect(!text.contains(symbol), "\(file) still declares \(symbol)")
            }
        }
    }

    @Test("the SDK 2 keep-alive and cancel host service bits are public and fixed")
    func hostServiceBitsArePublic() {
        #expect(PluginWire.HostServices.singleReplyKeepAlive.rawValue == 1)
        #expect(PluginWire.HostServices.requestCancellation.rawValue == 2)
        #expect(PluginWire.Method.cancel == "cancel")
        let granted = PluginHostServices(granted: [.singleReplyKeepAlive, .requestCancellation])
        #expect(granted.supportsCancellation)
        #expect(throws: PluginError.self) { try PluginHostServices.none.require(.requestCancellation) }
    }
}
