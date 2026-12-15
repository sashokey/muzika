import Foundation

nonisolated enum LyricsTTMLParser {
    private enum Space: String {
        case `default`, preserve
    }

    private final class Element {
        enum Content {
            case text(String)
            case element(Element)
        }

        let name: String
        let attributes: [String: String]
        let space: Space
        var contents: [Content] = []
        var interval = Interval(begin: 0, end: nil, hasBegin: false)

        init(name: String, attributes: [String: String], inheritedSpace: Space) {
            self.name = Self.localName(name)
            self.attributes = attributes
            space = attributes["xml:space"].flatMap(Space.init(rawValue:)) ?? inheritedSpace
        }

        subscript(attribute: String) -> String? {
            attributes[attribute] ?? attributes.first {
                Self.localName($0.key) == attribute
            }?.value
        }

        var role: String? { self["role"]?.lowercased() }

        private static func localName(_ value: String) -> String {
            value.split(separator: ":").last.map(String.init) ?? value
        }
    }

    private final class XMLReader: NSObject, XMLParserDelegate {
        var root: Element?
        private var stack: [Element] = []

        func parser(
            _ parser: XMLParser, didStartElement elementName: String,
            namespaceURI: String?, qualifiedName: String?, attributes: [String: String]
        ) {
            guard !Task.isCancelled, stack.count < 128 else {
                parser.abortParsing()
                return
            }
            let node = Element(name: elementName, attributes: attributes, inheritedSpace: stack.last?.space ?? .default)
            if let parent = stack.last {
                parent.contents.append(.element(node))
            } else {
                root = node
            }
            stack.append(node)
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String,
            namespaceURI: String?, qualifiedName: String?
        ) {
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.contents.append(.text(string))
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) {
            if let string = String(data: data, encoding: .utf8) {
                stack.last?.contents.append(.text(string))
            }
        }
    }

    private struct Interval {
        let begin: Double
        var end: Double?
        let hasBegin: Bool
        var sequential = false
    }

    private struct Timing {
        let frameRate: Double
        let subFrameRate: Double
        let tickRate: Double
        let absolute: Bool

        init(root: Element) {
            let baseRate = Self.positive(root["frameRate"]) ?? 30
            let ratio = root["frameRateMultiplier"]?.split(whereSeparator: \.isWhitespace) ?? []
            if ratio.count == 2, let numerator = Self.positive(String(ratio[0])),
               let denominator = Self.positive(String(ratio[1])) {
                frameRate = baseRate * numerator / denominator
            } else {
                frameRate = baseRate
            }
            subFrameRate = Self.positive(root["subFrameRate"]) ?? 1
            tickRate = Self.positive(root["tickRate"]) ?? (root["frameRate"] == nil ? 1 : frameRate * subFrameRate)
            absolute = root.attributes.contains {
                $0.key.hasPrefix("xmlns:") && $0.value.contains("apple.com/lyric-ttml")
            }
        }

        func resolve(_ node: Element, in parent: Interval, reference: Double? = nil) {
            guard !Task.isCancelled else { return }
            let origin = absolute ? 0 : (reference ?? parent.begin)
            let beginOffset = seconds(node["begin"])
            let endOffset = seconds(node["end"])
            let duration = seconds(node["dur"])
            let begin = beginOffset.map { origin + $0 } ?? (reference ?? parent.begin)
            let candidates = [
                parent.end,
                endOffset.map { origin + $0 },
                duration.map { begin + $0 }
            ]
            node.interval = Interval(
                begin: begin,
                end: candidates.compactMap { $0 }.min(),
                hasBegin: parent.hasBegin || reference != nil || beginOffset != nil || endOffset != nil || duration != nil,
                sequential: !absolute && node["timeContainer"] == "seq"
            )
            let implicitEnd = resolveChildren(of: node, in: parent)
            if !absolute, endOffset == nil, duration == nil, let implicitEnd {
                node.interval.end = implicitEnd
            }
        }

        private func resolveChildren(of node: Element, in parent: Interval) -> Double? {
            let sequential = node.interval.sequential
            var latestEnd: Double?
            var indefinite = false
            var textOnly = true
            for content in node.contents {
                switch content {
                case .text(let text):
                    if !sequential, text.contains(where: { !$0.isWhitespace }) { indefinite = true }
                case .element(let child):
                    textOnly = false
                    if child.name == "br" { continue }
                    resolve(child, in: node.interval, reference: sequential ? latestEnd : nil)
                    if let end = child.interval.end {
                        latestEnd = max(latestEnd ?? end, end)
                    } else {
                        indefinite = true
                    }
                }
            }
            if textOnly, node.name == "span", parent.sequential {
                return min(node.interval.begin, node.interval.end ?? node.interval.begin)
            }
            return indefinite ? nil : latestEnd
        }

        private func seconds(_ expression: String?) -> Double? {
            guard let value = expression?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            if value.contains(":") { return clock(value) }
            let units: [(String, Double)] = [
                ("ms", 0.001), ("h", 3_600), ("m", 60), ("s", 1),
                ("f", 1 / frameRate), ("t", 1 / tickRate)
            ]
            for (unit, multiplier) in units where value.hasSuffix(unit) {
                guard let amount = Double(value.dropLast(unit.count)), amount >= 0 else { return nil }
                let result = amount * multiplier
                return result.isFinite ? result : nil
            }
            return nil
        }

        private func clock(_ value: String) -> Double? {
            let fields = value.split(separator: ":", omittingEmptySubsequences: false)
            guard (2...4).contains(fields.count),
                  let minutes = Double(fields[fields.count == 2 ? 0 : 1]),
                  let seconds = Double(fields[fields.count == 2 ? 1 : 2]),
                  minutes >= 0, seconds >= 0, seconds < 60 else { return nil }
            let hours = fields.count == 2 ? 0 : Double(fields[0])
            guard let hours, hours >= 0, fields.count == 2 || minutes < 60 else { return nil }
            var result = hours * 3_600 + minutes * 60 + seconds
            if fields.count == 4 {
                let frameParts = fields[3].split(separator: ".", omittingEmptySubsequences: false)
                guard (1...2).contains(frameParts.count),
                      let frames = Double(frameParts[0]), frames >= 0, frames < frameRate else { return nil }
                let subframes = frameParts.count == 2 ? Double(frameParts[1]) : 0
                guard let subframes, subframes >= 0, subframes < subFrameRate else { return nil }
                result += (frames + subframes / subFrameRate) / frameRate
            }
            return result.isFinite ? result : nil
        }

        private static func positive(_ value: String?) -> Double? {
            guard let value, let number = Double(value), number.isFinite, number > 0 else { return nil }
            return number
        }
    }

    private enum Purpose: Hashable {
        case original, translation, pronunciation, background

        init(role: String?) {
            switch role {
            case "x-translation", "translation": self = .translation
            case "x-roman", "x-romanization", "x-transliteration", "x-romaji", "romanization": self = .pronunciation
            case "x-bg", "background": self = .background
            default: self = .original
            }
        }
    }

    private struct Text {
        var builder = LyricsTextBuilder()
        var pendingSpace = false
        var hasUntimedText = false
        private var atLineStart = true
        private var edges = LyricsTextBuilder.Edges.trim

        func finish() -> (text: String, words: [LyricsWord]) {
            builder.finish(edges: edges)
        }

        func finishLine(_ node: Element) -> (text: String, words: [LyricsWord], end: Double?) {
            let (text, words) = finish()
            var end = node.interval.end
            let hasUntimedParallelText = hasUntimedText && !node.interval.sequential
            if node["end"] == nil, node["dur"] == nil, !hasUntimedParallelText,
               let wordEnd = LyricsLine.knownWordEnd(words, in: text) {
                end = min(wordEnd, end ?? wordEnd)
            }
            return (text, words, end)
        }

        mutating func append(_ value: String, in node: Element) {
            guard !value.isEmpty else { return }
            let canExtendLine = !node.interval.sequential && node.interval.end != node.interval.begin
            if node.space == .preserve {
                edges = .preserve
                if canExtendLine && !hasUntimedText {
                    hasUntimedText = value.contains { !$0.isWhitespace }
                }
                if pendingSpace && !value.hasPrefix("\n") { builder.append(" ") }
                pendingSpace = false
                builder.append(value.replacingOccurrences(of: "\t", with: " "))
                atLineStart = value.hasSuffix("\n")
                return
            }
            for character in value {
                if character.isWhitespace {
                    pendingSpace = !atLineStart
                } else {
                    if canExtendLine { hasUntimedText = true }
                    if pendingSpace { builder.append(" ") }
                    builder.append(String(character))
                    pendingSpace = false
                    atLineStart = false
                }
            }
        }

        mutating func newLine() {
            if builder.count > 0 { builder.append("\n") }
            pendingSpace = false
            atLineStart = true
        }
    }

    private static func utf8XML(_ source: String) -> Data {
        guard source.hasPrefix("<?xml") else { return Data(source.utf8) }
        let xml = source.replacingOccurrences(
            of: #"^(<\?xml\s+version\s*=\s*['"]1\.[0-9]+['"])\s+encoding\s*=\s*(['"])[A-Za-z][A-Za-z0-9._-]*\2"#,
            with: "$1", options: .regularExpression
        )
        return Data(xml.utf8)
    }

    static func parse(_ source: String) -> LyricsDocument? {
        guard source.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              source.utf8.count <= 8 * 1_024 * 1_024 else { return nil }
        let reader = XMLReader()
        let parser = XMLParser(data: utf8XML(source))
        parser.shouldResolveExternalEntities = false
        unsafe parser.delegate = reader
        guard parser.parse(), let root = reader.root, root.name == "tt",
              !Task.isCancelled else { return nil }
        let timing = Timing(root: root)
        let supplements = headSupplements(root)
        var lines: [LyricsLine] = []
        for case .element(let body) in root.contents where body.name == "body" {
            timing.resolve(body, in: root.interval)
            read(body, timing: timing, supplements: supplements, into: &lines)
        }
        return lines.isEmpty ? nil : LyricsDocument(lines: lines)
    }

    private static func read(
        _ node: Element, timing: Timing,
        supplements: [String: [Purpose: Element]], into lines: inout [LyricsLine]
    ) {
        guard !Task.isCancelled else { return }
        if node.name == "p" {
            readLine(node, timing: timing, supplements: supplements, into: &lines)
            return
        }
        for case .element(let child) in node.contents {
            read(child, timing: timing, supplements: supplements, into: &lines)
        }
    }

    private static func readLine(
        _ node: Element, timing: Timing,
        supplements: [String: [Purpose: Element]], into lines: inout [LyricsLine]
    ) {
        let interval = node.interval
        var fields: [Purpose: Text] = [:]
        var background: [Element] = []
        collect(node, purpose: .original, fields: &fields, background: &background)
        let original = fields[.original]?.finishLine(node)
        if let original, !original.text.isEmpty {
            let key = node["key"] ?? node["id"] ?? ""
            for purpose in [Purpose.translation, .pronunciation] where fields[purpose] == nil {
                if let extra = supplements[key]?[purpose] {
                    timing.resolve(extra, in: interval)
                    collect(extra, purpose: purpose, fields: &fields, background: &background)
                }
            }
            let translation = fields[.translation]?.finish()
            let pronunciation = fields[.pronunciation]?.finish()
            lines.append(LyricsLine(
                id: lines.count, text: original.text,
                start: interval.hasBegin ? interval.begin : original.words.map(\.start).min(),
                end: original.end, words: original.words,
                translation: translation.flatMap { $0.text.isEmpty ? nil : $0.text },
                pronunciation: pronunciation.flatMap { $0.text.isEmpty ? nil : $0.text },
                translationWords: translation?.words ?? [], pronunciationWords: pronunciation?.words ?? []
            ))
        }
        for element in background {
            let span = element.interval
            var fields: [Purpose: Text] = [:]
            var nested: [Element] = []
            collect(element, purpose: .original, fields: &fields, background: &nested)
            guard let value = fields[.original]?.finishLine(element), !value.text.isEmpty else { continue }
            lines.append(LyricsLine(
                id: lines.count, text: value.text, start: span.hasBegin ? span.begin : value.words.map(\.start).min(),
                end: value.end, words: value.words, isBackground: true
            ))
        }
    }

    private static func collect(
        _ node: Element, purpose: Purpose,
        fields: inout [Purpose: Text], background: inout [Element]
    ) {
        guard !Task.isCancelled else { return }
        let position = fields[purpose, default: Text()].builder.count
        let hadUntimedText = fields[purpose, default: Text()].hasUntimedText
        for content in node.contents {
            switch content {
            case .text(let value):
                fields[purpose, default: Text()].append(value, in: node)
            case .element(let child):
                if child.name == "br" {
                    fields[purpose, default: Text()].newLine()
                    continue
                }
                let childPurpose = Purpose(role: child.role)
                if childPurpose == .background {
                    background.append(child)
                } else {
                    let activePurpose = childPurpose == .original ? purpose : childPurpose
                    collect(child, purpose: activePurpose, fields: &fields, background: &background)
                }
            }
        }
        let interval = node.interval
        if node.name == "span", interval.hasBegin, node["begin"] != nil || node["end"] != nil || node["dur"] != nil {
            fields[purpose, default: Text()].builder.mark(from: position, start: interval.begin, end: interval.end)
            if interval.begin.isFinite, let end = interval.end, end.isFinite, end >= interval.begin,
               fields[purpose, default: Text()].builder.count > position {
                fields[purpose]?.hasUntimedText = hadUntimedText
            }
        }
    }

    private static func headSupplements(_ root: Element) -> [String: [Purpose: Element]] {
        var supplements: [String: [Purpose: Element]] = [:]
        func visit(_ node: Element, purpose: Purpose?) {
            let active = switch node.name {
            case "translation", "translations": Purpose.translation
            case "transliteration", "transliterations", "romanization": Purpose.pronunciation
            default: purpose
            }
            if let active, let key = node["for"], supplements[key]?[active] == nil {
                supplements[key, default: [:]][active] = node
            }
            for case .element(let child) in node.contents { visit(child, purpose: active) }
        }
        for case .element(let child) in root.contents where child.name == "head" {
            visit(child, purpose: nil)
        }
        return supplements
    }
}
