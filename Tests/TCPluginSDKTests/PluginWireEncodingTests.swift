import Foundation
import Testing
@testable import TCPluginSDK

/// Audit 2026-12-07 PLG-10 (lagueux/tc4mac#285): the plugin wire encoding must
/// be explicit, frozen, and tolerant of additive forward-compatible frames.
@Suite("Plugin wire encoding")
struct PluginWireEncodingTests {
    // 2025-01-01T00:00:00Z = 757,382,400 s since Apple reference date 2001-01-01T00:00:00Z.
    private static let sampleDate = Date(timeIntervalSinceReferenceDate: 757_382_400)

    /// Builds expected golden frame bytes: 4-byte big-endian length + UTF-8 JSON.
    private static func goldenFrame(_ json: String) -> Data {
        let body = Data(json.utf8)
        let len = UInt32(body.count)
        var bytes = Data([
            UInt8((len >> 24) & 0xFF),
            UInt8((len >> 16) & 0xFF),
            UInt8((len >> 8) & 0xFF),
            UInt8(len & 0xFF)
        ])
        bytes.append(body)
        return bytes
    }

    @Test("an unknown error kind decodes as failed while preserving detail")
    func unknownErrorKindDecodesAsFailed() throws {
        let raw = Data(
            #"{"id":2,"error":{"kind":"quotaExceeded","detail":"disk full"},"isFinal":true}"#.utf8)
        let response = try PluginWire.decode(PluginWire.Response.self, from: raw)
        let error = try #require(response.error)
        #expect(error.kind == .failed)
        #expect(error.detail == "disk full")
        #expect(error.error == .failed("disk full"))

        // Non-string kinds remain malformed JSON, not silently accepted.
        let malformed = Data(
            #"{"id":2,"error":{"kind":123,"detail":"disk full"},"isFinal":true}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try PluginWire.decode(PluginWire.Response.self, from: malformed)
        }
    }

    @Test("a response without isFinal defaults to final; explicit null is rejected")
    func responseIsFinalSemantics() throws {
        let omitted = Data(#"{"id":3,"payload":"e30="}"#.utf8)
        let decoded = try PluginWire.decode(PluginWire.Response.self, from: omitted)
        #expect(decoded.id == 3)
        #expect(decoded.payload == Data("{}".utf8))
        #expect(decoded.isFinal == true)

        let partial = Data(#"{"id":3,"payload":"e30=","isFinal":false}"#.utf8)
        #expect(try PluginWire.decode(PluginWire.Response.self, from: partial).isFinal == false)

        let explicitNull = Data(#"{"id":3,"payload":"e30=","isFinal":null}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try PluginWire.decode(PluginWire.Response.self, from: explicitNull)
        }

        let wrongType = Data(#"{"id":3,"payload":"e30=","isFinal":"yes"}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try PluginWire.decode(PluginWire.Response.self, from: wrongType)
        }
    }

    @Test("manifests ignore unknown plugin types instead of failing to decode")
    func manifestToleratesUnknownPluginTypes() throws {
        let combined = Data(
            #"{"id":"com.example.combo","displayName":"Combo","version":"1.0.0","types":["content","sync"]}"#.utf8)
        let comboManifest = try PluginWire.decode(PluginManifest.self, from: combined)
        #expect(comboManifest.types == [.content])

        let futureOnly = Data(
            #"{"id":"com.example.future","displayName":"Future","version":"1.0.0","types":["sync"]}"#.utf8)
        let futureManifest = try PluginWire.decode(PluginManifest.self, from: futureOnly)
        #expect(futureManifest.types.isEmpty)

        // Non-string entries in `types` remain invalid manifests.
        let malformed = Data(
            #"{"id":"com.example.bad","displayName":"Bad","version":"1.0.0","types":[42]}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try PluginWire.decode(PluginManifest.self, from: malformed)
        }
    }

    @Test("golden hello request frame encodes and decodes fixed bytes")
    func goldenHelloRequestFrame() throws {
        // tc4mac advertises singleReplyKeepAlive (bit 0) and requestCancellation (bit 1) = 3.
        let activeServices: PluginWire.HostServices = [.singleReplyKeepAlive, .requestCancellation]
        #expect(PluginWire.HostServices.singleReplyKeepAlive.rawValue == 1)
        #expect(PluginWire.HostServices.requestCancellation.rawValue == 2)
        #expect(activeServices.rawValue == 3)

        let hostHello = PluginWire.HostHello(
            hostVersion: "1.0", minimumSDKVersion: 2, sdkVersion: 2,
            services: activeServices.rawValue)
        let innerJSON = #"{"hostVersion":"1.0","minimumSDKVersion":2,"sdkVersion":2,"services":3}"#
        let innerBase64 =
            "eyJob3N0VmVyc2lvbiI6IjEuMCIsIm1pbmltdW1TREtWZXJzaW9uIjoyLCJzZGtWZXJzaW9uIjoyLCJzZXJ2aWNlcyI6M30="
        let outerJSON = #"{"id":1,"method":"hello","payload":"\#(innerBase64)"}"#
        let expected = Self.goldenFrame(outerJSON)

        let payload = try PluginWire.encode(hostHello)
        #expect(payload == Data(innerJSON.utf8))
        let framed = try PluginWire.checkedFrame(
            try PluginWire.encode(PluginWire.Request(id: 1, method: "hello", payload: payload)))
        #expect(framed == expected)

        let length = try PluginWire.frameLength(Data(expected.prefix(4)))
        #expect(length == outerJSON.utf8.count)
        let decodedRequest = try PluginWire.decode(PluginWire.Request.self, from: Data(expected.dropFirst(4)))
        #expect(decodedRequest.id == 1)
        #expect(decodedRequest.method == "hello")
        let decodedHello = try PluginWire.decode(PluginWire.HostHello.self, from: decodedRequest.payload)
        #expect(decodedHello == hostHello)
        #expect(decodedHello.hostServices == activeServices)

        // Other hosts without these capabilities stay at services: 0.
        let zeroHello = PluginWire.HostHello(
            hostVersion: "1.0", minimumSDKVersion: 2, sdkVersion: 2, services: 0)
        let zeroInner = #"{"hostVersion":"1.0","minimumSDKVersion":2,"sdkVersion":2,"services":0}"#
        let zeroBase64 =
            "eyJob3N0VmVyc2lvbiI6IjEuMCIsIm1pbmltdW1TREtWZXJzaW9uIjoyLCJzZGtWZXJzaW9uIjoyLCJzZXJ2aWNlcyI6MH0="
        let zeroOuter = #"{"id":1,"method":"hello","payload":"\#(zeroBase64)"}"#
        #expect(try PluginWire.encode(zeroHello) == Data(zeroInner.utf8))
        #expect(try PluginWire.checkedFrame(
            try PluginWire.encode(PluginWire.Request(id: 1, method: "hello", payload: Data(zeroInner.utf8))))
            == Self.goldenFrame(zeroOuter))
        #expect(zeroHello.hostServices == [])
    }

    @Test("golden cancel request and single-reply keep-alive frames encode fixed bytes")
    func goldenCancelAndKeepAliveFrames() throws {
        // 1. cancel(id: 2) carried under a fresh request envelope id (3).
        let cancelPayload = try PluginWire.encode(PluginPayload.Cancel(id: 2))
        #expect(cancelPayload == Data(#"{"id":2}"#.utf8))
        let cancelOuter = #"{"id":3,"method":"cancel","payload":"eyJpZCI6Mn0="}"#
        let cancelFrame = try PluginWire.checkedFrame(
            try PluginWire.encode(PluginWire.Request(
                id: 3, method: PluginWire.Method.cancel, payload: cancelPayload)))
        #expect(cancelFrame == Self.goldenFrame(cancelOuter))
        let decodedCancelReq = try PluginWire.decode(
            PluginWire.Request.self, from: Data(cancelFrame.dropFirst(4)))
        #expect(decodedCancelReq.method == PluginWire.Method.cancel)
        #expect(try PluginWire.decode(PluginPayload.Cancel.self, from: decodedCancelReq.payload)
            == PluginPayload.Cancel(id: 2))

        // 2. Empty non-final keep-alive response.
        let emptyKeepAliveOuter = #"{"id":2,"isFinal":false}"#
        let emptyKeepAliveFrame = PluginWire.frame(
            try PluginWire.encode(PluginWire.Response(id: 2, isFinal: false)))
        #expect(emptyKeepAliveFrame == Self.goldenFrame(emptyKeepAliveOuter))

        // 3. Progress-bearing non-final keep-alive response.
        let progress = PluginPayload.Progress(source: "a.txt", percent: 50)
        let progressInner = #"{"percent":50,"source":"a.txt"}"#
        let progressPayload = try PluginWire.encode(progress)
        #expect(progressPayload == Data(progressInner.utf8))
        let progressOuter = #"{"id":2,"isFinal":false,"payload":"eyJwZXJjZW50Ijo1MCwic291cmNlIjoiYS50eHQifQ=="}"#
        let progressFrame = PluginWire.frame(
            try PluginWire.encode(PluginWire.Response(id: 2, payload: progressPayload, isFinal: false)))
        #expect(progressFrame == Self.goldenFrame(progressOuter))
        let decodedProgressResp = try PluginWire.decode(
            PluginWire.Response.self, from: Data(progressFrame.dropFirst(4)))
        #expect(!decodedProgressResp.isFinal)
        #expect(try PluginWire.decode(
            PluginPayload.Progress.self, from: try #require(decodedProgressResp.payload)) == progress)
    }

    @Test("HostHello decodes legacy empty {} from older hosts and preserves unknown service bits")
    func hostHelloLegacyAndUnknownBits() throws {
        // Pre-#285 hosts sent Empty() -> "{}". It must round-trip cleanly back
        // to "{}" rather than encoding a partial object init(from:) rejects.
        let legacy = try PluginWire.decode(PluginWire.HostHello.self, from: Data("{}".utf8))
        #expect(legacy == PluginWire.HostHello(
            hostVersion: nil,
            minimumSDKVersion: PluginWire.minimumSDKVersion,
            sdkVersion: PluginWire.sdkVersion,
            services: 0))
        let reencoded = try PluginWire.encode(legacy)
        #expect(reencoded == Data("{}".utf8))
        #expect(try PluginWire.decode(PluginWire.HostHello.self, from: reencoded) == legacy)

        // A nil hostVersion with non-legacy fields has no valid wire form.
        #expect(throws: EncodingError.self) {
            _ = try PluginWire.encode(PluginWire.HostHello(
                hostVersion: nil,
                minimumSDKVersion: PluginWire.minimumSDKVersion,
                sdkVersion: PluginWire.sdkVersion,
                services: 1))
        }

        // Unknown host capability bits and future keys are preserved/ignored.
        let future = Data(
            #"{"hostVersion":"2.0","minimumSDKVersion":2,"sdkVersion":2,"services":261,"extra":true}"#.utf8)
        let decoded = try PluginWire.decode(PluginWire.HostHello.self, from: future)
        #expect(decoded == PluginWire.HostHello(
            hostVersion: "2.0", minimumSDKVersion: 2, sdkVersion: 2, services: 261))

        // Partial or unknown-only objects are malformed, not legacy {}.
        #expect(throws: DecodingError.self) {
            _ = try PluginWire.decode(PluginWire.HostHello.self, from: Data(#"{"hostVersion":"1.0"}"#.utf8))
        }
        #expect(throws: DecodingError.self) {
            _ = try PluginWire.decode(PluginWire.HostHello.self, from: Data(#"{"garbage":1}"#.utf8))
        }
    }

    @Test("golden response frames pin 2001-epoch dates and double-base64 binary chunks")
    func goldenDateAndDoubleBase64Frames() throws {
        // 1. Entry with Apple 2001-epoch date.
        let entry = PluginPayload.Entry(
            name: "photo.jpg", isDirectory: false, size: 4096,
            modified: Self.sampleDate, posixPermissions: 0o644)
        let entryInner =
            #"{"isDirectory":false,"modified":757382400,"name":"photo.jpg","posixPermissions":420,"size":4096}"#
        let entryB64 =
            "eyJpc0RpcmVjdG9yeSI6ZmFsc2UsIm1vZGlmaWVkIjo3NTczODI0MDAsIm5hbWUiOiJwaG90by5qcGciLCJwb3Npe"
            + "FBlcm1pc3Npb25zIjo0MjAsInNpemUiOjQwOTZ9"
        let entryOuter = #"{"id":2,"isFinal":true,"payload":"\#(entryB64)"}"#
        let expectedEntryFrame = Self.goldenFrame(entryOuter)

        let encodedEntry = try PluginWire.encode(entry)
        #expect(encodedEntry == Data(entryInner.utf8))
        let entryFrame = PluginWire.frame(
            try PluginWire.encode(PluginWire.Response(id: 2, payload: encodedEntry, isFinal: true)))
        #expect(entryFrame == expectedEntryFrame)

        let decodedEntryResp = try PluginWire.decode(
            PluginWire.Response.self, from: Data(expectedEntryFrame.dropFirst(4)))
        let decodedEntry = try PluginWire.decode(
            PluginPayload.Entry.self, from: try #require(decodedEntryResp.payload))
        #expect(decodedEntry == entry)

        // 2. FieldValueDTO.date uses the same 2001-epoch number.
        let dateDTO = FieldValueDTO(.date(Self.sampleDate))
        let expectedDateDTO = Data(#"{"date":757382400,"kind":"date"}"#.utf8)
        #expect(try PluginWire.encode(dateDTO) == expectedDateDTO)
        #expect(try PluginWire.decode(FieldValueDTO.self, from: expectedDateDTO).value == .date(Self.sampleDate))

        // 3. Binary Chunk: raw bytes -> inner base64 -> outer payload base64 (~16/9).
        let rawBytes = Data([0x00, 0x01, 0x02, 0xFF])
        let chunkInner = #"{"data":"AAEC/w=="}"#
        let chunkOuter = #"{"id":4,"isFinal":true,"payload":"eyJkYXRhIjoiQUFFQy93PT0ifQ=="}"#
        let expectedChunkFrame = Self.goldenFrame(chunkOuter)

        let encodedChunk = try PluginWire.encode(PluginPayload.Chunk(data: rawBytes))
        #expect(encodedChunk == Data(chunkInner.utf8))
        let chunkFrame = PluginWire.frame(
            try PluginWire.encode(PluginWire.Response(id: 4, payload: encodedChunk, isFinal: true)))
        #expect(chunkFrame == expectedChunkFrame)

        let decodedChunkResp = try PluginWire.decode(
            PluginWire.Response.self, from: Data(expectedChunkFrame.dropFirst(4)))
        let decodedChunk = try PluginWire.decode(
            PluginPayload.Chunk.self, from: try #require(decodedChunkResp.payload))
        #expect(decodedChunk.data == rawBytes)
    }

    @Test("golden error frame, Hello response, and decoder leniency for slash escaping")
    func goldenErrorHelloAndSlashLeniency() throws {
        // PluginWire.Hello response.
        let hello = PluginWire.Hello(id: "com.example.demo", displayName: "Demo", sdkVersion: 2)
        let helloB64 = "eyJkaXNwbGF5TmFtZSI6IkRlbW8iLCJpZCI6ImNvbS5leGFtcGxlLmRlbW8iLCJzZGtWZXJzaW9uIjoyfQ=="
        let expectedHello = Self.goldenFrame(#"{"id":1,"isFinal":true,"payload":"\#(helloB64)"}"#)
        let helloFrame = PluginWire.frame(
            try PluginWire.encode(PluginWire.Response(id: 1, payload: try PluginWire.encode(hello))))
        #expect(helloFrame == expectedHello)

        // Error frame.
        let errorOuter = #"{"error":{"detail":"/missing","kind":"notFound"},"id":5,"isFinal":true}"#
        let expectedError = Self.goldenFrame(errorOuter)
        let errorFrame = PluginWire.frame(
            try PluginWire.encode(
                PluginWire.Response(id: 5, error: PluginWire.ErrorPayload(.notFound("/missing")))))
        #expect(errorFrame == expectedError)

        // Decoder accepts unsorted keys, whitespace, and Foundation-style \/ escapes.
        let escaped = Data("{\n  \"data\": \"AAEC\\/w==\" }\n".utf8)
        let chunk = try PluginWire.decode(PluginPayload.Chunk.self, from: escaped)
        #expect(chunk.data == Data([0x00, 0x01, 0x02, 0xFF]))
    }

    @Test("non-conforming floats and out-of-range frame headers are rejected")
    func rejectsNonConformingFloatsAndBadFrameLengths() {
        #expect(throws: (any Error).self) {
            _ = try PluginWire.encode(FieldValueDTO(.decimal(.nan)))
        }
        #expect(throws: (any Error).self) {
            _ = try PluginWire.encode(FieldValueDTO(.decimal(.infinity)))
        }
        #expect(throws: PluginError.self) {
            _ = try PluginWire.frameLength(Data([0x00, 0x00, 0x00, 0x00]))
        }
        let overMax = UInt32(PluginWire.maxFrameLength + 1)
        let overHeader = Data([
            UInt8((overMax >> 24) & 0xFF),
            UInt8((overMax >> 16) & 0xFF),
            UInt8((overMax >> 8) & 0xFF),
            UInt8(overMax & 0xFF)
        ])
        #expect(throws: PluginError.self) {
            _ = try PluginWire.frameLength(overHeader)
        }
    }
}
