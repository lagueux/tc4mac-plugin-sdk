import Foundation

/// The four plugin categories (Plugin System §1) — native equivalents of TC's
/// WCX/WFX/WLX/WDX. One bundle may implement several (combined plugins).
public enum PluginType: String, Codable, Sendable, CaseIterable {
    case packer      // WCX: new archive formats
    case filesystem  // WFX: new VFS schemes
    case viewer      // WLX: new Lister content types
    case content     // WDX: custom columns / fields
}

/// manifest.json inside a .tc4mplugin bundle (Plugin System §2): what the plugin
/// is and what it declares, read before any code runs.
public struct PluginManifest: Codable, Equatable, Sendable {
    /// Reverse-DNS identifier, unique per plugin ("com.example.sevenzip").
    public var id: String
    public var displayName: String
    /// Plugin's own version, "major.minor.patch".
    public var version: String
    /// Oldest tc4mac that can host it, "major.minor.patch".
    public var minHostVersion: String
    public var types: [PluginType]
    /// Packer: archive extensions served ("7z", "rar").
    public var extensions: [String]
    /// FileSystem: scheme names served ("gdrive").
    public var schemes: [String]
    /// Content: field ids provided ("bitrate", "exif.date").
    public var fields: [String]
    /// Executable leaf name below Contents/MacOS. Optional for SDK-2
    /// compatibility; hosts use the documented sealed-bundle fallbacks when
    /// it is absent.
    public var executable: String?

    public init(
        id: String,
        displayName: String,
        version: String,
        minHostVersion: String = "0.1.0",
        types: [PluginType],
        extensions: [String] = [],
        schemes: [String] = [],
        fields: [String] = [],
        executable: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.version = version
        self.minHostVersion = minHostVersion
        self.types = types
        self.extensions = extensions
        self.schemes = schemes
        self.fields = fields
        self.executable = executable
    }

    /// Optional arrays decode as empty so lean manifests stay lean. Unknown
    /// plugin category strings in `types` are ignored instead of rejecting the
    /// whole manifest, so a combined plugin with a future category still loads
    /// the categories this host understands.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        version = try container.decode(String.self, forKey: .version)
        minHostVersion = try container.decodeIfPresent(String.self, forKey: .minHostVersion)
            ?? "0.1.0"
        let rawTypes = try container.decode([String].self, forKey: .types)
        types = rawTypes.compactMap(PluginType.init(rawValue:))
        extensions = try container.decodeIfPresent([String].self, forKey: .extensions) ?? []
        schemes = try container.decodeIfPresent([String].self, forKey: .schemes) ?? []
        fields = try container.decodeIfPresent([String].self, forKey: .fields) ?? []
        executable = try container.decodeIfPresent(String.self, forKey: .executable)
    }
}

/// The boundary at which a manifest is being checked. Downloads are held to
/// the current authoring contract; already-installed plugins retain the
/// permissive identity/version behavior older tc4mac releases accepted.
public enum PluginManifestValidationContext: Sendable {
    case installation
    case installed
}

public struct PluginManifestValidationIssue: Error, Equatable, Sendable {
    public enum Field: String, Sendable {
        case id
        case displayName
        case version
        case minHostVersion
        case types
        case executable
    }

    public var field: Field

    public init(_ field: Field) {
        self.field = field
    }
}

extension PluginManifest {
    /// The installed name and executable leaf must fit one filesystem path
    /// component on the supported desktop filesystems (macOS and Linux).
    private static let maximumPathComponentBytes = 255

    /// One manifest validation implementation with an explicit compatibility
    /// boundary. Existing registry entries keep the old nonempty-id rule;
    /// newly installed input must be safe to turn into one filename and must
    /// use unambiguous numeric version triples.
    public func validationIssue(
        for context: PluginManifestValidationContext
    ) -> PluginManifestValidationIssue? {
        guard !id.isEmpty else { return PluginManifestValidationIssue(.id) }
        guard context == .installation else { return nil }

        let labels = id.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              id.utf8.count + ".tc4mplugin".utf8.count <= Self.maximumPathComponentBytes,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.unicodeScalars.allSatisfy(Self.isIdentifierCharacter)
              }) else {
            return PluginManifestValidationIssue(.id)
        }

        let scalars = displayName.unicodeScalars
        guard scalars.contains(where: {
            !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.controlCharacters.contains($0)
        }), !scalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return PluginManifestValidationIssue(.displayName)
        }
        guard HostVersion(exactly: version) != nil else {
            return PluginManifestValidationIssue(.version)
        }
        guard HostVersion(exactly: minHostVersion) != nil else {
            return PluginManifestValidationIssue(.minHostVersion)
        }
        guard !types.isEmpty else { return PluginManifestValidationIssue(.types) }
        if let executable, !Self.isSafeExecutableName(executable) {
            return PluginManifestValidationIssue(.executable)
        }
        return nil
    }

    /// A manifest executable and both compatibility fallbacks are leaf names,
    /// never paths. Containment is checked separately after symlink resolution.
    public static func isSafeExecutableName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && name.utf8.count <= maximumPathComponentBytes
            && !name.contains("/")
            && !name.unicodeScalars.contains { $0.value == 0 }
    }

    private static func isIdentifierCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 45, 48...57, 65...90, 97...122: true
        default: false
        }
    }
}

/// "1.2.3"-style version triple; anything missing parses as zero, extra
/// components are ignored. Enough for min-host gating — not full semver.
public struct HostVersion: Comparable, Sendable, Equatable {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public init(_ text: String) {
        let parts = text.split(separator: ".").map { Int($0) ?? 0 }
        major = parts.count > 0 ? parts[0] : 0
        minor = parts.count > 1 ? parts[1] : 0
        patch = parts.count > 2 ? parts[2] : 0
    }

    /// The install-time grammar: exactly three nonnegative decimal
    /// components, with no ignored suffixes or overflow.
    public init?(exactly text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ part in
                  !part.isEmpty && part.unicodeScalars.allSatisfy { 48...57 ~= $0.value }
              }),
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts[2]) else {
            return nil
        }
        self.init(major: major, minor: minor, patch: patch)
    }

    public static func < (lhs: HostVersion, rhs: HostVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
