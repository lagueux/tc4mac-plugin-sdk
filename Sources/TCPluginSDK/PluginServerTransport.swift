import Foundation

/// Reads length-prefixed JSON frames on a dedicated serial queue so blocking
/// pipe reads never occupy Swift's cooperative thread pool.
final class ServerFrameReader: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "tc4mac.plugin-server.read")

    init(handle: FileHandle) {
        self.handle = handle
    }

    /// Returns the next frame body, or `nil` on clean EOF at a frame boundary.
    /// Throws on truncated frames, invalid lengths, or I/O errors.
    func next() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard let header = try self.readExact(4, allowCleanEOF: true) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let length = try PluginWire.frameLength(header)
                    guard let body = try self.readExact(length, allowCleanEOF: false) else {
                        throw PluginError.failed("truncated plugin frame") // l10n:exempt: diagnostic
                    }
                    continuation.resume(returning: body)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func readExact(_ count: Int, allowCleanEOF: Bool) throws -> Data? {
        var collected = Data()
        collected.reserveCapacity(min(count, 65_536))
        while collected.count < count {
            let step = min(count - collected.count, 65_536)
            let chunk = try handle.read(upToCount: step) ?? Data()
            if chunk.isEmpty {
                if allowCleanEOF, collected.isEmpty { return nil }
                throw PluginError.failed("truncated plugin frame") // l10n:exempt: diagnostic
            }
            collected.append(chunk)
        }
        return collected
    }
}

/// Writes length-prefixed JSON frames atomically on a dedicated serial queue
/// so concurrent request tasks never interleave frame bytes or block the
/// cooperative pool.
final class ServerFrameWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "tc4mac.plugin-server.write")

    init(handle: FileHandle) {
        self.handle = handle
        // Turn broken pipes into EPIPE errors instead of terminating with SIGPIPE.
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func send(_ response: PluginWire.Response) async throws {
        let encoded = try PluginWire.encode(response)
        let framed = try PluginWire.checkedFrame(encoded)
        try await write(framed)
    }

    func sendReply<T: Encodable>(id: Int, value: T, isFinal: Bool = true) async throws {
        let payload = try PluginWire.encode(value)
        try await send(PluginWire.Response(id: id, payload: payload, isFinal: isFinal))
    }

    func sendEmpty(id: Int) async throws {
        try await send(PluginWire.Response(id: id))
    }

    func sendError(id: Int, error: PluginError) async {
        do {
            try await send(PluginWire.Response(id: id, error: PluginWire.ErrorPayload(error)))
        } catch {
            // If stdout is already closed or broken, the read loop will exit on EOF.
        }
    }

    private func write(_ framed: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.handle.write(contentsOf: framed)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Carries the active long single-reply request id for file-system plugins
/// reporting progress through the `PluginHostServices` given to `connect`.
enum PluginServerRequestContext {
    @TaskLocal static var keepAliveRequestID: Int?
}

/// Forwards `PluginProgress` updates as non-final `PluginPayload.Progress`
/// keep-alive frames on the active request. `PluginHostServices` only exposes
/// this reporter when the host granted `.singleReplyKeepAlive`.
struct WireProgressReporter: PluginProgressReporting {
    private let explicitRequestID: Int?
    private let writer: ServerFrameWriter

    init(requestID: Int?, writer: ServerFrameWriter) {
        self.explicitRequestID = requestID
        self.writer = writer
    }

    func report(_ progress: PluginProgress) async -> Bool {
        if Task.isCancelled { return false }
        guard let requestID = explicitRequestID ?? PluginServerRequestContext.keepAliveRequestID
        else { return !Task.isCancelled }
        let payload = PluginPayload.Progress(
            source: progress.source,
            destination: progress.destination,
            bytesTransferred: progress.bytesTransferred,
            totalBytes: progress.totalBytes,
            percent: progress.percent)
        do {
            let encoded = try PluginWire.encode(payload)
            try await writer.send(PluginWire.Response(
                id: requestID, payload: encoded, isFinal: false))
            return !Task.isCancelled
        } catch {
            return false
        }
    }
}
