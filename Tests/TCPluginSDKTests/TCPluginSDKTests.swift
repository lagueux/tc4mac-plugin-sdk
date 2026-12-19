import Foundation
import Testing
@testable import TCPluginSDK

/// Proves the author-facing SDK compiles and works WITHOUT the host module
/// (TCPluginKit is never imported here) — the whole point of the split: a
/// third-party plugin depends only on TCPluginSDK.
@Suite("Plugin SDK contract")
struct TCPluginSDKTests {
    /// A plugin author can implement ContentProvider against the SDK alone.
    private struct StubProvider: ContentProvider {
        let providerID = "com.example.stub"
        func fields() -> [FieldDescriptor] {
            [FieldDescriptor(id: FieldID(rawValue: "greeting"), displayName: "Greeting", kind: .text)]
        }
        func value(of field: FieldID, forFileAt url: URL) async throws -> FieldValue? {
            field.rawValue == "greeting" ? .text("hello") : nil
        }
    }

    @Test("a provider built on the SDK advertises and resolves its fields")
    func providerContract() async throws {
        let provider = StubProvider()
        #expect(provider.fields().first?.id == FieldID(rawValue: "greeting"))
        let value = try await provider.value(
            of: FieldID(rawValue: "greeting"), forFileAt: URL(filePath: "/tmp/x"))
        #expect(value == .text("hello"))
    }

    @Test("manifests decode with optional arrays defaulting empty")
    func manifestDecoding() throws {
        let lean = #"{"id":"com.x.y","displayName":"Y","version":"1.0.0","types":["content"]}"#
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(lean.utf8))
        #expect(manifest.types == [.content])
        #expect(manifest.extensions.isEmpty)
    }

    @Test("field value DTO round-trips every value kind across the wire codec")
    func dtoRoundTrip() throws {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let values: [FieldValue] = [
            .text("hi"),
            .number(320),
            .decimal(12.2, display: "12.2 MP"),
            .boolean(true),
            .date(stamp)
        ]
        for value in values {
            let data = try PluginWire.encode(FieldValueDTO(value))
            let restored = try PluginWire.decode(FieldValueDTO.self, from: data).value
            #expect(restored == value)
        }
    }
}
