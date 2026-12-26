import CryptoKit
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
    private var violation: Violation?
    private var reviewedStorage = false

    private static let storageDigests = [
        "Modules/Playback/FrequencySpectrum.swift": "3c806c8d72777de702e741e49d7df671fa2aa5c0886d217abaa9f7cfb0ebb24b",
        "Modules/Library/LibrarySourceWatcher.swift": "ce6a9c00b419a2a9a75328e9d68a53c364bddd5f1ff7eb7c7785a4675d2f127b"
    ]

    init(path: String) {
        self.path = path
        super.init(viewMode: .sourceAccurate)
    }

    func check(_ source: String) throws {
        guard ["unchecked", "unsafe", "preconcurrency", "diagnose", "!", "Any", "safe", "extension"].contains(where: source.contains) else { return }
        walk(Parser.parse(source: source))
        if let violation { throw violation }
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        if case .identifier(let name) = token.tokenKind,
           ["unsafeBitCast", "unsafeDowncast", "unsafelyUnwrapped"].contains(name.trimmingCharacters(in: CharacterSet(charactersIn: "`"))) {
            violation = Violation(path, "Unchecked conversion or unwrap")
        }
        if token.text == "Any", token.tokenKind == .keyword(.Any), !isFrameworkSignature(token) {
            violation = Violation(path, "Narrow Any at the framework boundary")
        }
        return .visitChildren
    }

    private func isFrameworkSignature(_ token: TokenSyntax) -> Bool {
        var ancestor = token.parent
        while let node = ancestor {
            if node.is(CodeBlockSyntax.self) { return false }
            if let signature = node.as(FunctionSignatureSyntax.self),
               let method = signature.parent?.as(FunctionDeclSyntax.self),
               method.modifiers.contains(where: { $0.name.text == "override" }),
               let type = method.parent?.parent?.parent?.parent?.as(ClassDeclSyntax.self) {
                let declaration = method.name.text + signature.trimmedDescription
                switch (path, type.name.text, declaration) {
                case ("Modules/Lyrics/TimedLyricsScrollView.swift", "LyricsCanvas", "accessibilityChildren() -> [Any]?"),
                     ("Modules/Lyrics/TimedLyricsScrollView.swift", "LyricsAccessibilityRow", "accessibilityValue() -> Any?"),
                     ("Modules/NowPlaying/SmoothSeekSlider.swift", "NativeSeekSlider", "accessibilityValue() -> Any?"),
                     ("Modules/NowPlaying/SmoothSeekSlider.swift", "NativeSeekSlider", "setAccessibilityValue(_ accessibilityValue: Any?)"):
                    return true
                case ("Tests/Architecture/ArchitectureCheck.swift", "MemoryDefaults", _),
                     ("Tests/Performance/PerformanceProbe.swift", "BenchmarkDefaults", _):
                    return declaration == "object(forKey defaultName: String) -> Any?"
                        || declaration == "set(_ value: Any?, forKey defaultName: String)"
                case ("Tests/Playback/ConfirmedPlaybackCheck.swift", "Defaults", _):
                    return declaration == "object(forKey key: String) -> Any?" || declaration == "set(_ value: Any?, forKey key: String)"
                default: return false
                }
            }
            ancestor = node.parent
        }
        return false
    }

    override func visit(_ node: ForceUnwrapExprSyntax) -> SyntaxVisitorContinueKind {
        violation = Violation(path, "Forced unwrap")
        return .visitChildren
    }

    override func visit(_ node: ImplicitlyUnwrappedOptionalTypeSyntax) -> SyntaxVisitorContinueKind {
        violation = Violation(path, "Implicitly unwrapped optional")
        return .visitChildren
    }

    override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
        if node.optionalMark?.tokenKind == .exclamationMark {
            violation = Violation(path, "Implicitly unwrapped initializer")
        }
        return .visitChildren
    }

    override func visit(_ node: UnresolvedAsExprSyntax) -> SyntaxVisitorContinueKind {
        if node.questionOrExclamationMark?.tokenKind == .exclamationMark {
            violation = Violation(path, "Forced cast")
        }
        return .visitChildren
    }

    override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind {
        if node.questionOrExclamationMark?.tokenKind == .exclamationMark {
            violation = Violation(path, "Forced try")
        }
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        let type = node.extendedType.lastToken(viewMode: .sourceAccurate)?.text.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        if type == "SpectrumFFT" || type == "LibrarySourceWatcher" {
            violation = Violation(path, "Keep reviewed storage operations inside the @safe declaration")
        }
        return .visitChildren
    }

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        let name = node.attributeName.trimmedDescription
        switch name {
        case "safe":
            guard !reviewedStorage, let expected = Self.storageDigests[path],
                  let type = node.parent?.parent?.as(ClassDeclSyntax.self),
                  type.parent?.parent?.parent?.is(SourceFileSyntax.self) == true else {
                violation = Violation(path, "Unreviewed @safe declaration")
                return .skipChildren
            }
            let digest = SHA256.hash(data: Data(type.trimmedDescription.utf8))
            let hex = digest.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
            if hex != expected {
                violation = Violation(path, "Review changes to @safe storage and its operations")
            }
            reviewedStorage = true
        case "unsafe":
            violation = Violation(path, "Unapproved @unsafe declaration")
        case "unchecked":
            violation = Violation(path, "Unapproved @unchecked conformance")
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

    override func visit(_ node: DeclModifierSyntax) -> SyntaxVisitorContinueKind {
        if node.detail?.detail.text == "unsafe" {
            violation = Violation(path, "Unapproved \(node.name.text)(unsafe)")
        }
        return .visitChildren
    }
}

enum BuildPolicy {
    static let sources = ["App", "UI", "Modules"]
    static let roots = sources + ["Resources"]
    static let suites = ["Architecture", "Lyrics", "Performance", "Playback"]
    static let required = ["SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
                           "SWIFT_STRICT_MEMORY_SAFETY": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                           "SWIFT_ENFORCE_EXCLUSIVE_ACCESS": "on", "SWIFT_DISABLE_SAFETY_CHECKS": "NO",
                           "SWIFT_UPCOMING_FEATURE_EXISTENTIAL_ANY": "YES",
                           "OTHER_SWIFT_FLAGS": "-require-explicit-sendable -warn-implicit-overrides"]
    static let forbiddenFlags = ["-suppress-warnings", "-no-warnings-as-errors", "-Wwarning",
                                 "-language-mode", "-strict-concurrency", "-swift-version",
                                 "-strict-memory-safety", "-disable-strict-memory-safety", "-Ounchecked",
                                 "-suppress-remarks", "-disable-diagnostic", "-diagnostic-style=ignore",
                                 "-enforce-exclusivity", "-remove-runtime-asserts", "-disable-availability-checking",
                                 "-disable-upcoming-feature", "-enable-upcoming-feature", "-assert-config",
                                 "-disable-dynamic-actor-isolation", "-disable-actor-data-race-checks", "-disable-sandbox"]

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
                 "ADDITIONAL_SWIFT_DRIVER_FLAGS" where !value.isEmpty,
                 "EXCLUDED_SOURCE_FILE_NAMES" where !value.isEmpty,
                 "INCLUDED_SOURCE_FILE_NAMES" where !value.isEmpty,
                 "SWIFT_OPTIMIZATION_LEVEL" where value.contains("-Ounchecked"):
                throw Violation(path, "Disallowed \(setting) = \(value)")
            default: break
            }
        }
    }

    static func checkProject(_ root: URL) throws {
        let path = "muzika.xcodeproj/project.pbxproj"
        let data = try Data(contentsOf: root.appending(path: path))
        guard let project = try unsafe PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary,
              let objects = project["objects"] as? [String: NSDictionary],
              let rootID = project["rootObject"] as? String,
              let list = objects[rootID]?["buildConfigurationList"] as? String,
              let configs = objects[list]?["buildConfigurations"] as? [String], !configs.isEmpty else {
            throw Violation(path, "Cannot read project configurations")
        }
        let inputs = (["Scripts", "Tests"] + roots + [path, "Version.xcconfig"]).map { "$(SRCROOT)/" + $0 }
        let groups = objects.filter { $0.value["isa"] as? String == "PBXFileSystemSynchronizedRootGroup" }
        guard let targets = objects[rootID]?["targets"] as? [String], targets.count == 1,
              objects.values.filter({ $0["isa"] as? String == "PBXNativeTarget" }).count == 1,
              let main = objects[rootID]?["mainGroup"] as? String,
              let children = objects[main]?["children"] as? [String],
              objects[main]?["path"] == nil, objects[main]?["sourceTree"] as? String == "<group>",
              objects[rootID]?["projectDirPath"] as? String == "", objects[rootID]?["projectRoot"] as? String == "",
              groups.count == roots.count,
              !objects.values.contains(where: { ($0["isa"] as? String)?.hasSuffix("ExceptionSet") == true }) else {
            throw Violation(path, "Expected one target with synchronized source roots")
        }
        for target in targets {
            guard objects[target]?["isa"] as? String == "PBXNativeTarget",
                  let ids = objects[target]?["fileSystemSynchronizedGroups"] as? [String],
                  ids == children.filter({ groups[$0] != nil }),
                  ids.compactMap({ groups[$0]?["path"] as? String }) == roots, ids.count == roots.count,
                  groups.values.allSatisfy({ $0.count == 3 && $0["sourceTree"] as? String == "<group>" }),
                  let phases = objects[target]?["buildPhases"] as? [String], phases.count == 4,
                  phases.compactMap({ objects[$0]?["isa"] as? String }) ==
                    ["PBXShellScriptBuildPhase", "PBXSourcesBuildPhase", "PBXFrameworksBuildPhase", "PBXResourcesBuildPhase"],
                  phases.allSatisfy({ (objects[$0]?["files"] as? [String])?.isEmpty == true }),
                  let first = phases.first, let policy = objects[first],
                  policy["inputPaths"] as? [String] == inputs,
                  policy["alwaysOutOfDate"] as? String == "1",
                  policy["runOnlyForDeploymentPostprocessing"] as? String == "0",
                  policy["buildActionMask"] as? String == "2147483647",
                  policy["shellPath"] as? String == "/bin/bash",
                  policy["shellScript"] as? String == #"bash "$SRCROOT/Scripts/check-swift.sh""# else {
                throw Violation(path, "Run all source checks before compiling each target")
            }
        }
        for id in configs where objects[id]?["buildSettings"] == nil {
            throw Violation(path, "Missing project build settings")
        }
        for (id, object) in objects where object["isa"] as? String == "XCBuildConfiguration" {
            guard let settings = object["buildSettings"] as? [String: String] else {
                throw Violation(path, "Invalid build settings")
            }
            try checkSettings(settings, path: path, requireAll: configs.contains(id))
        }
    }

    static func checkConfiguration(_ source: String, path: String) throws {
        for line in source.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /^\s*(\w+)(?:\[[^\]]+\])*\s*=\s*(.*)$/) else { continue }
            let value = match.2.split(separator: "//", maxSplits: 1).first ?? ""
            try checkSettings([String(match.1): value.trimmingCharacters(in: .whitespaces)], path: path)
        }
    }

    static func checkTools(_ commands: [String], path: String) throws {
        let options = ["--strict", "--disallow-any-expr", "--disallow-any-explicit", "--disallow-any-decorated",
                       "--disallow-any-unimported", "--disallow-any-generics", "--disallow-subclassing-any",
                       "--warn-unreachable", "--strict-equality-for-none", "--strict-bytes", "--no-incremental",
                       "--warn-unused-configs", "--disallow-redefinition"]
        let codes = ["explicit-override", "mutable-override", "redundant-self", "unimported-reveal", "exhaustive-match",
                     "ignore-without-code", "unused-awaitable", "possibly-undefined", "redundant-expr", "truthy-bool",
                     "truthy-iterable", "deprecated"]
        let calls = commands.filter { $0.contains("-m mypy --config-file") }
        guard calls.count == 1, let invocation = calls.first else { throw Violation(path, "Missing mypy check") }
        let arguments = invocation.split(whereSeparator: \.isWhitespace).map(String.init)
        let prefix = [#""${tools}/bin/python3.15""#, "-Werror", "-I", "-m", "mypy", "--config-file", #""$1/mypy.ini""#]
        let required = prefix + ["--xml-report", #""$1/report""#] + options
        let diagnostics = codes.flatMap { ["--enable-error-code", $0] }
        guard arguments == required + diagnostics + [#""${modules[@]}""#],
              commands.contains(#""${tools}/bin/shellcheck" --norc --enable=all --severity=style "${scripts[@]}""#),
              commands.contains(#""${tools}/bin/python3.15" -Werror -I Scripts/check_types.py "$1/report" "${modules[@]}""#),
              commands.contains(#"*.sh) bash -n "${file}"; scripts+=("${file}") ;;"#),
              commands.filter({ $0.contains("--require-hashes") }).count == 3 else {
            throw Violation(path, "Invalid tool checks")
        }
    }

    static func checkScript(_ source: String, path: String) throws {
        let commands = source.replacingOccurrences(of: "\\\n", with: " ")
        let executable = commands.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("#") }
        let suite = suites.first { path == "Tests/\($0)/run.sh" }
        if path.hasPrefix("Scripts/") || path == "Tests/run.sh" || suite != nil {
            guard executable.first == "set -euo pipefail" else { throw Violation(path, "Missing strict Bash options") }
        }
        if let suite {
            let arguments = suite == "Architecture" ? #" "$@""# : ""
            let call = #"bash "${root}/Scripts/check-swift.sh" \#(suite) "${scratch}""# + arguments
            guard executable.filter({ $0.contains("Scripts/check-swift.sh") }) == [call] else {
                throw Violation(path, "Check and compile the entire test suite")
            }
        }
        if path == "Scripts/check-tools.sh" { try checkTools(executable, path: path) }
        let compiler = "xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety " +
            "-require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked " +
            #"-enable-upcoming-feature ExistentialAny -parse-as-library "$@" "${sources[@]}" > "${log}" 2>&1 || {"#
        let gate = path == "Scripts/check-swift.sh"
        guard executable.filter({ $0.contains(/\bswiftc\b/) }) == (gate ? [compiler] : []) else {
            throw Violation(path, "Use only the shared strict Swift compiler invocation")
        }
        if path == "Scripts/package.sh" {
            let check = #"verified="$(python3.15 -Werror -I "${root}/Scripts/check_membership.py" --package "${target}" "${app}/Contents/Resources")""#
            guard let validation = executable.firstIndex(of: check),
                  executable.contains(#"if [[ "${verified}" != --package ]]; then"#),
                  let publish = executable.firstIndex(of: #"ln "${archive}" "${output}/${name}""#), validation < publish else {
                throw Violation(path, "Verify Xcode sources and packaged resources before delivery")
            }
        }
        if gate {
            let all = suites.joined(separator: " ")
            guard executable.contains(#""${scratch}/SwiftPolicy" "${root}""#),
                  executable.contains(#"bash "${root}/Scripts/check-tools.sh" "${scratch}""#),
                  executable.contains(#""${scratch}/SwiftPolicy" --types "${root}" "${sources[@]}" < "${scratch}/bindings""#),
                  executable.contains(#"local tests=("${root}/Tests/${suite}/"*.swift)"#),
                  executable.contains(#"verified="$(python3.15 -Werror -I "${root}/Scripts/check_membership.py" "${role}" "${log}" "${sources[@]}")""#),
                  executable.contains(#"if [[ "${verified}" != "${role}" ]]; then"#),
                  executable.contains(#"check_types App "${target[@]}""#),
                  executable.contains(#"check_types LyricsWide "${options[@]}""#),
                  executable.contains(#"check_types "${suite}" "${options[@]}""#),
                  executable.contains(#"for suite in \#(all); do check_suite "${suite}"; done ;;"#) else {
                throw Violation(path, "Missing mandatory analysis")
            }
        }
        if commands.contains(/#\s*shellcheck\s+/) {
            throw Violation(path, "ShellCheck directives are not permitted")
        }
        for line in executable where line != compiler {
            let python = /\bpython(?:3(?:\.\d+)?)?\b/
            if line.contains(python) {
                let arguments = line.replacing(/\bpython3\.15\b["']?\s+-Werror\s+-I(?=\s|$)/, with: "")
                if arguments.contains(python) || arguments.contains("-W") || line.contains("<<") {
                    throw Violation(path, "Run Python with -Werror and no warning overrides")
                }
            }
            if forbiddenFlags.contains(where: line.contains) || line.contains(/(?:^|[\s(])["']?@[^\s]+/) ||
                line.contains(/(?:^|[\s(])["']?-D/) && line != "options+=(-D MUZIKA_PLAYBACK_TESTS)" {
                throw Violation(path, "Swift compiler settings overridden")
            }
        }
    }
}

func checkFiles(in directory: URL, root: URL) throws {
    let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    for file in entries {
        let path = String(file.path.dropFirst(root.path.count + 1))
        if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            throw Violation(path, "Cannot verify a linked source")
        }
        if file.hasDirectoryPath {
            if [".git", ".build", ".superpowers"].contains(file.lastPathComponent) { continue }
            try checkFiles(in: file, root: root)
            continue
        }
        switch file.pathExtension {
        case "swift":
            let parent = String(path.dropLast(file.lastPathComponent.count + 1))
            let suite = BuildPolicy.suites.contains { parent == "Tests/\($0)" }
            guard BuildPolicy.sources.contains(where: { path.hasPrefix($0 + "/") }) ||
                ((parent == "Scripts" || suite) && !file.lastPathComponent.hasPrefix(".")) else {
                throw Violation(path, "Swift source is outside the checked modules")
            }
            try SourcePolicy(path: path).check(String(contentsOf: file, encoding: .utf8))
        case "py", "pyi":
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains(/#\s*(?:type:\s*ignore|mypy:)/) {
                throw Violation(path, "Inline type-checking overrides are not permitted")
            }
        case "sh": try BuildPolicy.checkScript(String(contentsOf: file, encoding: .utf8), path: path)
        case "xcconfig": try BuildPolicy.checkConfiguration(String(contentsOf: file, encoding: .utf8), path: path)
        case "pyw", "bash", "zsh":
            throw Violation(path, "Use a checked source extension")
        default:
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            if try handle.read(upToCount: 2) == Data("#!".utf8) {
                throw Violation(path, "Unregistered executable script")
            }
        }
    }
}

func check(_ root: URL) throws {
    try BuildPolicy.checkProject(root)
    let settings = ProcessInfo.processInfo.environment
    try BuildPolicy.checkSettings(settings, path: "Xcode", requireAll: settings["TARGET_NAME"] != nil)
    for folder in BuildPolicy.roots + ["Tests", "Scripts"] {
        guard FileManager.default.fileExists(atPath: root.appending(path: folder).path) else {
            throw Violation(folder, "Missing source directory")
        }
    }
    let runners = BuildPolicy.suites.map { "Tests/\($0)/run.sh" }
    for path in runners + ["Tests/run.sh", "Scripts/check-swift.sh", "Scripts/check-tools.sh", "Scripts/check_membership.py", "Scripts/package.sh"] {
        guard FileManager.default.fileExists(atPath: root.appending(path: path).path) else {
            throw Violation(path, "Missing checks")
        }
    }
    try checkFiles(in: root, root: root)
}

private func frameworkParameter(root: URL, file: String, location: String, parameter: String) throws -> Bool {
    func matches(_ relativePath: String) -> Bool {
        file == root.appending(path: relativePath).path
    }

    guard let match = location.firstMatch(of: /\.swift:(\d+):\d+\s-/),
          let line = Int(match.1), line > 0 else { return false }
    let source = try String(contentsOfFile: file, encoding: .utf8).components(separatedBy: "\n")
    guard source.indices.contains(line - 1) else { return false }
    let declaration = source[line - 1].trimmingCharacters(in: .whitespaces)
    if matches("App/Window/MainWindow.swift") || matches("Modules/NowPlaying/PlayerControls.swift") {
        return parameter.contains(#"(parameter "token""#) && declaration == "}.map { token -> @MainActor () -> Void in"
            && source.indices.contains(line) && source[line].trimmingCharacters(in: .whitespaces) == "{ NSEvent.removeMonitor(token) }"
    }
    if matches("Modules/NowPlaying/SmoothSeekSlider.swift") {
        return declaration.hasPrefix("override func setAccessibilityValue(_ accessibilityValue: Any?)")
    }
    let defaults = ["Tests/Architecture/ArchitectureCheck.swift", "Tests/Performance/PerformanceProbe.swift",
                    "Tests/Playback/ConfirmedPlaybackCheck.swift"]
    return defaults.contains(where: matches) && declaration.hasPrefix("override func set(_ value: Any?, forKey ")
}

func checkTypes(_ files: [String], root: URL) throws {
    var pending = Set(files)
    guard pending.count == files.count else { throw Violation("SwiftPolicy", "Duplicate Swift input") }
    var current = ""
    var parameterList = ""
    var observedBindings = false
    while let line = readLine() {
        if line.hasPrefix("(source_file ") {
            current = String(line.dropFirst(14).dropLast())
            guard pending.remove(current) != nil else { throw Violation(current, "Duplicate or unexpected Swift source") }
            parameterList = ""
        } else if line.contains("(parameter_list ") {
            parameterList = line
        } else if line.contains("(parameter "), line.contains(/interface_type="[^"]*\bAny\b/),
                  try !frameworkParameter(root: root, file: current, location: parameterList, parameter: line) {
            throw Violation(current, "Narrow closure parameter of type Any")
        } else if line.contains("(pattern_named ") {
            observedBindings = true
            if line.contains(/type="[^"]*\bAny\b/) {
                throw Violation(current, "Binding erases its type to Any. Narrow the value immediately. \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
    if let missing = pending.sorted().first { throw Violation(missing, "Missing Swift type information") }
    if !observedBindings { throw Violation(current, "Missing Swift bindings") }
}

@main
enum SwiftPolicy {
    static func main() {
        do {
            let arguments = CommandLine.arguments
            if arguments.count == 3, arguments[1] == "--performance-plan",
               let mode = PerformanceScenario.Mode(rawValue: arguments[2]) {
                for action in PerformanceScenario.required(for: mode) { print(action.rawValue) }
            } else if arguments.count == 3, arguments[1] == "--verify-run" {
                do {
                    try verifyRun(URL(filePath: arguments[2], directoryHint: .isDirectory))
                } catch {
                    throw Violation("Tests", "Invalid completion evidence: \(error)")
                }
            } else if arguments.count > 3, arguments[1] == "--types" {
                let root = URL(filePath: arguments[2], directoryHint: .isDirectory)
                try checkTypes(Array(arguments.dropFirst(3)), root: root)
            } else if arguments.count == 2 {
                try check(URL(filePath: arguments[1], directoryHint: .isDirectory))
            } else {
                throw Violation("SwiftPolicy", "Invalid arguments")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    private static func verifyRun(_ folder: URL) throws {
        let runID = folder.lastPathComponent
        for name in ["Architecture", "Lyrics", "Fixtures", "Playback", "SwiftPolicy"] {
            let file = folder.appending(path: name)
            guard try Data(contentsOf: file) == Data(runID.utf8) else {
                throw Violation(name, "Missing or stale completion")
            }
        }
        for mode: PerformanceScenario.Mode in [.suite, .home] {
            let file = folder.appending(path: "\(mode.rawValue).json")
            let results = try JSONDecoder().decode([ScenarioResult].self, from: Data(contentsOf: file))
            let expected = PerformanceScenario.required(for: mode).map {
                ScenarioResult(action: $0.rawValue, iteration: 1, runID: runID)
            }
            guard !results.isEmpty, results == expected else {
                throw Violation(mode.rawValue, "Incomplete or stale performance report")
            }
        }
    }
}
