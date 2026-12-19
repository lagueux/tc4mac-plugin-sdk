import Foundation

/// What the host granted a plugin at handshake (Plugin System §3): the
/// `HostHello.services` bits, and the services that follow from them. A
/// service the host did not grant is absent, never a silent stand-in, so a
/// plugin can tell "not offered" from "offered and declined".
///
/// TC hands a WFX plugin a ProgressProc at `FsInit`, and a WCX plugin gets the
/// same progress/cancel contract through ProcessDataProc. The wire carries
/// that one service: progress, through keep-alive frames on a long request,
/// and the cancellation that comes back through it. Cancellation only exists
/// where progress is reported, exactly as in TC.
public struct PluginHostServices: Sendable {
    /// The host's `HostHello.services` bits. Unknown bits are kept, and
    /// ignored, as the wire requires.
    public let granted: PluginWire.HostServices

    /// Where progress goes. Present only when the host granted
    /// `.singleReplyKeepAlive` and something receives the reports.
    public let progress: (any PluginProgressReporting)?

    /// True when the host sends `cancel` for a request it abandons.
    public var supportsCancellation: Bool { granted.contains(.requestCancellation) }

    public init(granted: PluginWire.HostServices, progress: (any PluginProgressReporting)? = nil) {
        self.granted = granted
        self.progress = granted.contains(.singleReplyKeepAlive) ? progress : nil
    }

    public init(hostHello: PluginWire.HostHello, progress: (any PluginProgressReporting)? = nil) {
        self.init(granted: hostHello.hostServices, progress: progress)
    }

    /// Nothing granted: what a plugin gets from a host older than the
    /// service bits.
    public static let none = PluginHostServices(granted: [])

    /// Refuses, with `PluginError.notSupported`, unless every bit of
    /// `services` was granted.
    public func require(_ services: PluginWire.HostServices) throws {
        guard granted.isSuperset(of: services) else {
            throw PluginError.notSupported(
                "The host does not offer this service.") // l10n:exempt: boundary key
        }
    }
}

/// Receives a plugin's progress reports.
public protocol PluginProgressReporting: Sendable {
    /// Progress for a running operation. Returns false once the user has
    /// cancelled: the plugin must then stop and report `.cancelled`.
    func report(_ progress: PluginProgress) async -> Bool
}

/// How far along an operation is. `bytesTransferred` is cumulative for the
/// current item; a plugin that cannot measure bytes may send `percent` alone.
public struct PluginProgress: Sendable, Equatable {
    public var source: String
    public var destination: String?
    public var bytesTransferred: Int64?
    public var totalBytes: Int64?
    /// 0…100 when the plugin knows it, nil for indeterminate work.
    public var percent: Int?

    public init(
        source: String, destination: String? = nil,
        bytesTransferred: Int64? = nil, totalBytes: Int64? = nil, percent: Int? = nil
    ) {
        self.source = source
        self.destination = destination
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.percent = percent
    }
}

/// What went wrong in a plugin call. Deliberately small and mapped onto
/// VFSError by the host adapter, so plugin failures reach the user through
/// the same one error vocabulary as everything else.
public enum PluginError: Error, Sendable, Equatable {
    case notFound(String)
    case alreadyExists(String)
    case permissionDenied(String)
    case cancelled
    case notSupported(String)
    case failed(String)
}
