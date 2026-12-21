import Foundation
import TCPluginSDK
import Testing

/// The public SDK declares only what the wire carries (audit 2026-12-07
/// PLG-11): every capability bit, option bit and content case reaches a host
/// reader, and no member survives that the host can never call. An option
/// set cannot be enumerated at run time, so this reads the declarations.
@Suite("The SDK surface matches the wire")
struct PluginSDKSurfaceTests {
    private static let sdkFolder = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/TCPluginSDK")

    /// The file's text with line comments removed, so prose never counts.
    private static func source(_ file: String) throws -> String {
        let url = sdkFolder.appending(path: file)
        try #require(FileManager.default.fileExists(atPath: url.path), "missing \(url.path)")
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }

    /// The body of `kind name { … }`, found by brace matching.
    private static func body(of kind: String, _ name: String, in text: String) throws -> String {
        let header = try #require(text.range(of: "\(kind) \(name):"), "no \(kind) \(name)")
        let open = try #require(text[header.upperBound...].firstIndex(of: "{"))
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" { depth -= 1; if depth == 0 { break } }
            index = text.index(after: index)
        }
        return String(text[text.index(after: open)..<index])
    }

    /// The names declared at the start of a line after `keyword`
    /// (`static let` for option bits, `case` for enum cases).
    private static func names(after keyword: String, in body: String) -> Set<String> {
        Set(body.split(separator: "\n").compactMap { line -> String? in
            let words = line.split(whereSeparator: { " \t(:=".contains($0) })
            let keywordWords = keyword.split(separator: " ")
            let start = words.firstIndex(of: keywordWords[0]) ?? words.endIndex
            let after = start + keywordWords.count
            guard after < words.count,
                  Array(words[start..<after]) == keywordWords else { return nil }
            return String(words[after])
        })
    }

    @Test("file-system capabilities are the five bits the host honours")
    func fileSystemCapabilityBits() throws {
        let body = try Self.body(
            of: "struct", "FileSystemPluginCapabilities", in: Self.source("FileSystemPlugin.swift"))
        #expect(Self.names(after: "static let", in: body).subtracting(["allSupported"])
            == ["write", "delete", "makeDirectory", "rename", "resume"])
    }

    @Test("packer capabilities are only the bit archive.pack honours")
    func packerCapabilityBits() throws {
        let body = try Self.body(of: "struct", "PackerCapabilities", in: Self.source("PackerPlugin.swift"))
        #expect(Self.names(after: "static let", in: body).subtracting(["allSupported"]) == ["create"])
    }

    @Test("viewer options and content are what view.render carries")
    func viewerOptionsAndContent() throws {
        let text = try Self.source("ViewerPlugin.swift")
        let options = try Self.body(of: "struct", "ViewerOptions", in: text)
        #expect(Self.names(after: "static let", in: options) == ["wrapText", "quickView"])
        let content = try Self.body(of: "enum", "ViewerContent", in: text)
        #expect(Self.names(after: "case", in: content) == ["text", "html", "image", "pdf", "properties"])
    }

    @Test("no member survives that no wire method carries")
    func noUncarriedMembers() throws {
        let absent: [String: [String]] = [
            "FileSystemPlugin.swift": [
                "func execute(", "func operationWillBegin(", "func operationDidEnd(",
                "PluginExecVerb", "PluginExecResult", "PluginOperation"
            ],
            "PackerPlugin.swift": [
                "func canHandle(", "func nextVolume(", "func delete(",
                "posixPermissions", "moveFiles", "var encrypt"
            ],
            "ViewerPlugin.swift": ["func thumbnail("],
            "PluginHostServices.swift": [
                "PluginLogEvent", "PluginPrompt", "PluginSecretOperation",
                "func log(", "func request(", "func secret("
            ]
        ]
        for (file, members) in absent.sorted(by: { $0.key < $1.key }) {
            let text = try Self.source(file)
            for member in members {
                #expect(!text.contains(member), "\(file) still declares \(member)")
            }
        }
    }

    @Test("wire sdkVersion remains 2 across the bundle extension cutover")
    func wireSDKVersionRemainsTwo() {
        #expect(PluginWire.sdkVersion == 2)
    }
}
