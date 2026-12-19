import Foundation
import Synchronization
import TCPluginSDK
import Testing

/// Deterministic one-shot signal for coordinating concurrent pipe tests
/// without wall-clock sleeps.
final class AsyncSignal: Sendable {
    private struct State {
        var signaled = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var isSignaled: Bool {
        state.withLock { $0.signaled }
    }

    func signal() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard !state.signaled else { return [] }
            state.signaled = true
            let current = state.waiters
            state.waiters.removeAll()
            return current
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> Bool in
                if state.signaled { return true }
                state.waiters.append(continuation)
                return false
            }
            if immediate { continuation.resume() }
        }
    }
}

/// Drives a `PluginServer` in memory over two `Foundation.Pipe` pairs with
/// zero subprocess spawn and zero `TCPluginKit` dependency.
final class PipeClient: @unchecked Sendable {
    private let hostToPlugin = Pipe()
    private let pluginToHost = Pipe()
    private let readQueue = DispatchQueue(label: "tc4mac.pipe-client.read")
    private let closeState = Mutex(false)

    var serverInput: FileHandle { hostToPlugin.fileHandleForReading }
    var serverOutput: FileHandle { pluginToHost.fileHandleForWriting }

    init() {
        _ = fcntl(hostToPlugin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func start(_ server: PluginServer) -> Task<Void, Never> {
        let input = serverInput
        let output = serverOutput
        return Task {
            await server.run(input: input, output: output)
        }
    }

    /// Runs a plugin executable as a child process on the same pipes, as
    /// the host does. Closes this side's copies of the child's ends so the
    /// child sees end of input when `closeInput()` is called.
    func launch(_ executable: URL) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.standardInput = hostToPlugin
        process.standardOutput = pluginToHost
        try process.run()
        try hostToPlugin.fileHandleForReading.close()
        try pluginToHost.fileHandleForWriting.close()
        return process
    }

    func sendRequest(id: Int, method: String, payload: Data = Data()) throws {
        let request = PluginWire.Request(id: id, method: method, payload: payload)
        let framed = try PluginWire.checkedFrame(try PluginWire.encode(request))
        try hostToPlugin.fileHandleForWriting.write(contentsOf: framed)
    }

    func sendRequest<T: Encodable>(id: Int, method: String, value: T) throws {
        try sendRequest(id: id, method: method, payload: try PluginWire.encode(value))
    }

    func sendRaw(_ bytes: Data) throws {
        try hostToPlugin.fileHandleForWriting.write(contentsOf: bytes)
    }

    func closeInput() {
        let shouldClose = closeState.withLock { closed -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        do {
            try hostToPlugin.fileHandleForWriting.close()
        } catch {
            // Closing an already-closed test pipe is benign.
        }
    }

    func finish(_ serverTask: Task<Void, Never>) async {
        closeInput()
        await serverTask.value
        for handle in [
            hostToPlugin.fileHandleForReading,
            pluginToHost.fileHandleForWriting,
            pluginToHost.fileHandleForReading
        ] {
            do {
                try handle.close()
            } catch {
                // Handle already closed.
            }
        }
    }

    func readResponse() async throws -> PluginWire.Response? {
        guard let frame = try await nextFrame() else { return nil }
        return try PluginWire.decode(PluginWire.Response.self, from: frame)
    }

    func readAllResponses(for id: Int) async throws -> [PluginWire.Response] {
        var collected: [PluginWire.Response] = []
        while let response = try await readResponse() {
            if response.id == id {
                collected.append(response)
                if response.isFinal { return collected }
            }
        }
        return collected
    }

    func hello(id: Int = 1, services: Int = 3) async throws -> PluginWire.Hello {
        try sendRequest(
            id: id,
            method: PluginWire.Method.hello,
            value: PluginWire.HostHello(hostVersion: "1.0", services: services))
        let response = try #require(try await readResponse())
        #expect(response.id == id)
        #expect(response.error == nil)
        #expect(response.isFinal)
        let payload = try #require(response.payload)
        return try PluginWire.decode(PluginWire.Hello.self, from: payload)
    }

    private func nextFrame() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async {
                do {
                    guard let header = try self.readExact(4, allowCleanEOF: true) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let length = try PluginWire.frameLength(header)
                    guard let body = try self.readExact(length, allowCleanEOF: false) else {
                        continuation.resume(throwing: PluginError.failed("truncated response frame"))
                        return
                    }
                    continuation.resume(returning: body)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func readExact(_ count: Int, allowCleanEOF: Bool) throws -> Data? {
        let handle = pluginToHost.fileHandleForReading
        var collected = Data()
        collected.reserveCapacity(min(count, 65_536))
        while collected.count < count {
            let step = min(count - collected.count, 65_536)
            let chunk = try handle.read(upToCount: step) ?? Data()
            if chunk.isEmpty {
                if allowCleanEOF, collected.isEmpty { return nil }
                throw PluginError.failed("unexpected EOF on test pipe")
            }
            collected.append(chunk)
        }
        return collected
    }
}
