import Foundation
import SwiftParser
import SwiftSyntax

struct Violation: Error, CustomStringConvertible {
    let description: String

    init(_ path: String, _ detail: String) {
        description = "\(path): error: \(detail)"
    }
}

final class SourcePolicy: SyntaxVisitor {
    let path: String
    private var acceptedMailbox = false
    private var violation: Violation?

    init(path: String) {
        self.path = path
        super.init(viewMode: .sourceAccurate)
    }

    func check(_ source: String) throws {
        guard ["unchecked", "unsafe", "preconcurrency", "diagnose"].contains(where: source.contains) else { return }
        walk(Parser.parse(source: source))
        if let violation { throw violation }
    }

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        let name = node.attributeName.trimmedDescription
        switch name {
        case "unchecked":
            if !acceptedMailbox && isApprovedMailbox(node) {
                acceptedMailbox = true
            } else {
                violation = Violation(path, "Unapproved @unchecked conformance")
            }
        case "preconcurrency":
            violation = Violation(path, "Unapproved @preconcurrency")
        case "diagnose":
            let arguments = node.arguments?.tokens(viewMode: .sourceAccurate).map(\.text) ?? []
            if let label = arguments.firstIndex(of: "as"),
               let level = arguments.dropFirst(label + 2).first, ["ignored", "warning"].contains(level) {
                violation = Violation(path, "Warning suppression or demotion in @diagnose")
            }
        default: break
        }
        return .visitChildren
    }

    private func isApprovedMailbox(_ node: AttributeSyntax) -> Bool {
        guard path == "muzika/Playback/FrequencySpectrum.swift",
              let type = node.parent?.parent?.as(AttributedTypeSyntax.self),
              type.baseType.trimmedDescription == "Sendable",
              let inheritance = type.parent?.as(InheritedTypeSyntax.self),
              let declaration = inheritance.parent?.parent?.parent?.as(ClassDeclSyntax.self)
        else { return false }
        return declaration.name.text == "SpectrumMailbox" &&
            declaration.parent?.parent?.parent?.is(SourceFileSyntax.self) == true
    }

    override func visit(_ node: DeclModifierSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "nonisolated", node.detail?.detail.text == "unsafe" {
            violation = Violation(path, "Unapproved nonisolated(unsafe)")
        }
        return .visitChildren
    }
}

enum BuildPolicy {
    static let required = ["SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES"]
    static let forbiddenFlags = ["-suppress-warnings", "-no-warnings-as-errors", "-Wwarning",
                                 "-language-mode", "-strict-concurrency", "-swift-version"]

    static func checkSettings(_ settings: [String: String], path: String, requireAll: Bool = false) throws {
        if requireAll {
            for key in required.keys where settings[key] == nil {
                throw Violation(path, "Missing \(key)")
            }
        }
        for (setting, value) in settings {
            let key = String(setting.prefix { $0 != "[" })
            if let expected = required[key], value != expected {
                throw Violation(path, "\(setting) must be \(expected)")
            }
            switch key {
            case "SWIFT_SUPPRESS_WARNINGS" where value != "NO",
                 "SWIFT_WARNINGS_AS_WARNINGS_GROUPS" where !value.isEmpty,
                 "OTHER_SWIFT_FLAGS" where forbiddenFlags.contains(where: value.contains):
                throw Violation(path, "Disallowed \(setting) = \(value)")
            default: break
            }
        }
    }

    static func checkProject(_ root: URL) throws {
        let path = "muzika.xcodeproj/project.pbxproj"
        let data = try Data(contentsOf: root.appending(path: path))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let project = plist as? [String: Any],
              let objects = project["objects"] as? [String: [String: Any]],
              let rootID = project["rootObject"] as? String,
              let list = objects[rootID]?["buildConfigurationList"] as? String,
              let configs = objects[list]?["buildConfigurations"] as? [String], !configs.isEmpty else {
            throw Violation(path, "Cannot read project configurations")
        }
        for id in configs where objects[id]?["buildSettings"] == nil {
            throw Violation(path, "Missing project build settings")
        }
        for (id, object) in objects where object["isa"] as? String == "XCBuildConfiguration" {
            guard let settings = object["buildSettings"] as? [String: Any] else {
                throw Violation(path, "Invalid build settings")
            }
            try checkSettings(settings.mapValues { String(describing: $0) }, path: path, requireAll: configs.contains(id))
        }
    }

    static func checkConfiguration(_ source: String, path: String) throws {
        for line in source.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /^\s*(\w+)(?:\[[^\]]+\])*\s*=\s*(.*)$/) else { continue }
            let value = match.2.split(separator: "//", maxSplits: 1).first ?? ""
            try checkSettings([String(match.1): value.trimmingCharacters(in: .whitespaces)], path: path)
        }
    }

    static func checkScript(_ source: String, path: String) throws {
        let commands = source.replacingOccurrences(of: "\\\n", with: " ")
        for line in commands.split(whereSeparator: \.isNewline) {
            guard line.first(where: { !$0.isWhitespace }) != "#" else { continue }
            let python = /\bpython(?:3(?:\.\d+)?)?\b/
            if line.contains(python) {
                let arguments = line.replacing(/\bpython3\b["']?\s+-Werror(?=\s|$)/, with: "")
                if arguments.contains(python) || arguments.contains("-W") {
                    throw Violation(path, "Run Python with -Werror and no warning overrides")
                }
            }
            let remaining = line.replacing(/\bswiftc\b["']?\s+-swift-version\s+6\s+-warnings-as-errors(?=\s|$)/, with: "")
            if remaining.contains(/\bswiftc\b/) {
                throw Violation(path, "Each swiftc invocation must begin with -swift-version 6 -warnings-as-errors")
            }
            if forbiddenFlags.contains(where: remaining.contains) {
                throw Violation(path, "Swift compiler settings overridden")
            }
        }
    }
}

func checkFiles(in directory: URL, root: URL) throws {
    let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    for file in entries {
        if file.hasDirectoryPath {
            if directory != root || ["muzika", "Tests", "Scripts"].contains(file.lastPathComponent) {
                try checkFiles(in: file, root: root)
            }
            continue
        }
        let path = String(file.path.dropFirst(root.path.count + 1))
        switch file.pathExtension {
        case "swift": try SourcePolicy(path: path).check(String(contentsOf: file, encoding: .utf8))
        case "sh": try BuildPolicy.checkScript(String(contentsOf: file, encoding: .utf8), path: path)
        case "xcconfig": try BuildPolicy.checkConfiguration(String(contentsOf: file, encoding: .utf8), path: path)
        default: break
        }
    }
}

func check(_ root: URL) throws {
    try BuildPolicy.checkProject(root)
    try BuildPolicy.checkSettings(ProcessInfo.processInfo.environment, path: "Xcode")
    for folder in ["muzika", "Tests", "Scripts"] {
        guard FileManager.default.fileExists(atPath: root.appending(path: folder).path) else {
            throw Violation(folder, "Missing source directory")
        }
    }
    try checkFiles(in: root, root: root)
}

do {
    try check(URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory))
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
