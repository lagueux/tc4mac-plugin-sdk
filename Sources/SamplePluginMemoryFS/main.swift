import Foundation
import TCPluginSDK

/// A file-system and content sample plugin built on `TCPluginSDK`'s
/// `PluginServer`, and the fixture the host's process tests run against.
/// It serves a small tree held in memory, exercising handshake, streamed
/// listing, pull-based read, staged write, mkdir, delete, rename, probe,
/// cancellation, and content fields without network or disk state.
private actor MemoryStore {
    private var files: [String: Data] = [
        // The served tree is sample content, not app UI — hence the markers.
        "/readme.txt": Data("This file lives inside a plugin, not on disk.\n".utf8), // l10n:exempt: sample data
        "/notes/todo.md": Data("- prove the wire works\n".utf8) // l10n:exempt: sample data
    ]
    private var directories: Set<String> = ["/", "/notes"]

    func children(of path: String) throws -> [PluginPayload.Entry] {
        guard directories.contains(path) else { throw PluginError.notFound(path) }
        let prefix = path == "/" ? "/" : path + "/"
        let folders = directories
            .filter { $0 != path && $0.hasPrefix(prefix) }
            .filter { !$0.dropFirst(prefix.count).contains("/") }
            .map { PluginPayload.Entry(name: String($0.dropFirst(prefix.count)), isDirectory: true) }
        let items = files.keys
            .filter { $0.hasPrefix(prefix) && !$0.dropFirst(prefix.count).contains("/") }
            .map {
                PluginPayload.Entry(
                    name: String($0.dropFirst(prefix.count)), isDirectory: false,
                    size: Int64(files[$0]?.count ?? 0), modified: Date(timeIntervalSince1970: 0))
            }
        return (folders + items).sorted { $0.name < $1.name }
    }

    func entry(at path: String) throws -> PluginPayload.Entry {
        let name = (path as NSString).lastPathComponent
        if directories.contains(path) {
            return PluginPayload.Entry(name: name, isDirectory: true)
        }
        guard let data = files[path] else { throw PluginError.notFound(path) }
        return PluginPayload.Entry(
            name: name, isDirectory: false, size: Int64(data.count),
            modified: Date(timeIntervalSince1970: 0))
    }

    func contents(of path: String) throws -> Data {
        guard let data = files[path] else { throw PluginError.notFound(path) }
        return data
    }

    func existingPrefix(of path: String, length: Int) -> Data {
        guard let data = files[path] else { return Data() }
        return Data(data.prefix(length))
    }

    func write(_ path: String, _ data: Data) {
        files[path] = data
    }

    func makeDirectory(_ path: String) throws {
        guard !directories.contains(path) else { throw PluginError.alreadyExists(path) }
        directories.insert(path)
    }

    func delete(_ path: String, isDirectory: Bool) throws {
        if isDirectory {
            guard directories.remove(path) != nil else { throw PluginError.notFound(path) }
        } else {
            guard files.removeValue(forKey: path) != nil else { throw PluginError.notFound(path) }
        }
    }

    func rename(_ path: String, to newPath: String, copy: Bool) throws {
        guard let data = files[path] else { throw PluginError.notFound(path) }
        files[newPath] = data
        if !copy { files[path] = nil }
    }

    func destinationState(of path: String) -> PluginDestinationState {
        guard let existing = files[path] else { return .absent }
        // Claiming resumable lets the host offer Resume in the collision dialog.
        return .existsResumable(offset: UInt64(existing.count))
    }
}

/// Deliberately short reads (16 bytes), proving the host keeps pulling until
/// the empty end-of-file chunk.
private actor MemoryReadStream: PluginReadStream {
    private let data: Data
    private var offset: Int

    init(data: Data, offset: UInt64) {
        self.data = data
        self.offset = min(Int(offset), data.count)
    }

    func read(upTo maxBytes: Int) async throws -> Data {
        let end = min(offset + min(maxBytes, 16), data.count)
        let chunk = Data(data[offset..<end])
        offset = end
        return chunk
    }

    func close() async {}
}

/// Stages written bytes and publishes into `MemoryStore` only on `commit()`.
private actor MemoryWriteStream: PluginWriteStream {
    private let path: String
    private var staged: Data
    private let store: MemoryStore

    init(path: String, initial: Data, store: MemoryStore) {
        self.path = path
        self.staged = initial
        self.store = store
    }

    func write(_ data: Data) async throws {
        staged.append(data)
    }

    func commit() async throws {
        await store.write(path, staged)
    }

    func abort() async {
        staged.removeAll()
    }
}

private struct MemoryFileSystemPlugin:
    WritableFileSystemPlugin, DeletableFileSystemPlugin, DirectoryCreatingFileSystemPlugin,
    RenamableFileSystemPlugin, ResumableFileSystemPlugin {
    let store = MemoryStore()

    func list(_ path: String) -> AsyncThrowingStream<[PluginPayload.Entry], Error> {
        let store = self.store
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // "/slow" streams five one-entry batches with real pauses —
                    // the shape a device catalog has, and the regression bed
                    // for concurrent stats and cancellation.
                    if path == "/slow" {
                        for index in 1...5 {
                            try await Task.sleep(for: .milliseconds(100))
                            continuation.yield([
                                PluginPayload.Entry(
                                    name: "slow-\(index)", isDirectory: false, size: Int64(index))
                            ])
                        }
                        continuation.finish()
                        return
                    }
                    continuation.yield(try await store.children(of: path))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stat(_ path: String) async throws -> PluginPayload.Entry {
        try await store.entry(at: path)
    }

    func openRead(_ path: String, offset: UInt64) async throws -> any PluginReadStream {
        let data = try await store.contents(of: path)
        return MemoryReadStream(data: data, offset: offset)
    }

    func openWrite(_ path: String, resumeAt: UInt64?) async throws -> any PluginWriteStream {
        let kept: Data
        if let resumeAt {
            kept = await store.existingPrefix(of: path, length: Int(resumeAt))
        } else {
            kept = Data()
        }
        return MemoryWriteStream(path: path, initial: kept, store: store)
    }

    func makeDirectory(_ path: String) async throws {
        try await store.makeDirectory(path)
    }

    func delete(_ path: String, isDirectory: Bool) async throws {
        try await store.delete(path, isDirectory: isDirectory)
    }

    func rename(_ path: String, to newPath: String, copy: Bool) async throws {
        try await store.rename(path, to: newPath, copy: copy)
    }

    func probe(_ path: String) async throws -> PluginDestinationState {
        await store.destinationState(of: path)
    }
}

private struct MemoryContentProvider: ContentProvider {
    var providerID: String { "com.tc4mac.sample.memoryfs" }

    func fields() -> [FieldDescriptor] {
        [
            FieldDescriptor(
                id: FieldID(rawValue: "memoryfs.name"),
                displayName: "Name", // l10n:exempt: sample plugin content
                kind: .text)
        ]
    }

    func value(of field: FieldID, forFileAt url: URL) async throws -> FieldValue? {
        // The three answers a host must tell apart: a value, no value for
        // a file named "blank", and a failure for one named "fails".
        let name = url.lastPathComponent
        if name == "fails" {
            throw PluginError.failed("cannot read this file") // l10n:exempt: sample plugin content
        }
        if name == "blank" {
            return nil
        }
        return .text(name)
    }
}

let server = PluginServer(
    id: "com.tc4mac.sample.memoryfs",
    displayName: "Memory File System (sample)", // l10n:exempt: sample plugin content
    fileSystem: MemoryFileSystemPlugin(),
    content: MemoryContentProvider())
await server.run()
