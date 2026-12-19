import Foundation

/// Shared JSON codec for the SDK 2 host↔plugin wire (Plugin System §2,
/// audit 2026-12-07 PLG-10). Both sides construct their encoder and decoder
/// here so the wire format is explicit and frozen rather than left to
/// Foundation defaults.
///
/// Frozen SDK 2 encoding strategies:
/// - **Dates:** `.deferredToDate` — JSON number of seconds since Apple's
///   reference date (`2001-01-01T00:00:00Z`, i.e. `unix_seconds - 978307200`).
/// - **Binary data (`Data`):** `.base64` — standard RFC 4648 base64 string.
///   Because `Request.payload` and `Response.payload` are `Data`, inner method
///   JSON is base64-encoded inside the envelope, and binary fields inside an
///   inner payload (`Chunk.data`, `WriteChunk.data`, `ViewFile.prefix`,
///   `ViewContent.data`) are base64 inside base64 (~16/9 of raw size).
/// - **Keys:** `.useDefaultKeys` — exact camelCase property names.
/// - **Floating point:** `.throw` on non-conforming values (`NaN`, `±Infinity`
///   are rejected per RFC 8259).
/// - **Formatting (encoder):** `[.sortedKeys, .withoutEscapingSlashes]` for
///   compact, deterministic RFC 8259 output. The decoder accepts any key order,
///   insignificant whitespace, and both `/` and `\/`.
///
/// Changing the date representation or eliminating double-base64 payloads is
/// planned for SDK 3 (with a host window of 2…3) and is not part of SDK 2.
extension PluginWire {
    /// A fresh `JSONEncoder` configured with the frozen SDK 2 wire strategies.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.dataEncodingStrategy = .base64
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.nonConformingFloatEncodingStrategy = .throw
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// A fresh `JSONDecoder` configured with the frozen SDK 2 wire strategies.
    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        decoder.dataDecodingStrategy = .base64
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.nonConformingFloatDecodingStrategy = .throw
        return decoder
    }

    /// Encodes a wire envelope or payload using the frozen SDK 2 strategies.
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try makeEncoder().encode(value)
    }

    /// Decodes a wire envelope or payload using the frozen SDK 2 strategies.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }
}
