import Foundation
import Testing
import TCPluginSDK

/// A newly installed plugin is published as `<id>.tc4mplugin`, which must fit
/// one 255-byte path component (#572): ids up to 244 UTF-8 bytes install,
/// 245 do not. Already-installed plugins keep the permissive rule.
@Suite("Manifest id length bound")
struct PluginManifestIDLengthTests {
    /// A two-label identifier of exactly `bytes` UTF-8 bytes.
    private func id(bytes: Int) -> String {
        "com." + String(repeating: "a", count: bytes - 4)
    }

    private func manifest(id: String) -> PluginManifest {
        PluginManifest(id: id, displayName: "Probe", version: "1.0.0", types: [.filesystem])
    }

    @Test("a 244-byte id installs: <id>.tc4mplugin is exactly 255 bytes")
    func longestIDInstalls() {
        let id = id(bytes: 244)
        #expect(id.utf8.count == 244)
        #expect((id + ".tc4mplugin").utf8.count == 255)
        #expect(manifest(id: id).validationIssue(for: .installation) == nil)
    }

    @Test("a 245-byte id is refused for installation")
    func oneByteTooLongIsRefused() {
        let id = id(bytes: 245)
        #expect(id.utf8.count == 245)
        #expect(manifest(id: id).validationIssue(for: .installation)
                == PluginManifestValidationIssue(.id))
    }

    @Test("an installed plugin with a 245-byte id is still accepted")
    func installedKeepsPermissiveRule() {
        #expect(manifest(id: id(bytes: 245)).validationIssue(for: .installed) == nil)
    }

    @Test("multi-byte UTF-8 ids at or beyond the byte boundary fail installation but remain accepted when installed")
    func multiByteUTF8Boundaries() {
        let exact244 = "com." + String(repeating: "\u{00E9}", count: 120) // 4 + 240 = 244 UTF-8 bytes
        let over244 = "com." + String(repeating: "\u{00E9}", count: 121)  // 4 + 242 = 246 UTF-8 bytes
        let emoji244 = "com." + String(repeating: "\u{1F600}", count: 60) // 4 + 240 = 244 UTF-8 bytes
        #expect(exact244.utf8.count == 244)
        #expect(over244.utf8.count == 246)
        #expect(emoji244.utf8.count == 244)

        for candidate in [exact244, over244, emoji244] {
            #expect(manifest(id: candidate).validationIssue(for: .installation)
                    == PluginManifestValidationIssue(.id))
            #expect(manifest(id: candidate).validationIssue(for: .installed) == nil)
        }
        #expect(manifest(id: "").validationIssue(for: .installation) == PluginManifestValidationIssue(.id))
        #expect(manifest(id: "").validationIssue(for: .installed) == PluginManifestValidationIssue(.id))
    }
}
