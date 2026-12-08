import Foundation

/// One rule "this, say or show as that". Rules for the book change the text on the page; rules for speech change
/// only what the voice says, such as a name it reads wrong.
public struct TextReplacement: Codable, Hashable, Identifiable, Sendable {
    public enum Scope: String, Codable, Sendable, CaseIterable {
        case book, speech
    }

    public var id: UUID
    public var find: String
    public var replace: String
    public var scope: Scope
    public var enabled: Bool

    public init(id: UUID = UUID(), find: String, replace: String, scope: Scope, enabled: Bool = true) {
        self.id = id
        self.find = find
        self.replace = replace
        self.scope = scope
        self.enabled = enabled
    }
}

public extension Array where Element == TextReplacement {
    /// Active non-empty rules matching `scopes`, in order.
    fileprivate func active(for scopes: Set<TextReplacement.Scope>) -> [TextReplacement] {
        guard !isEmpty else { return [] }
        return filter { $0.enabled && scopes.contains($0.scope) && !$0.find.isEmpty }
    }

    /// The text with every rule of the given scopes that is switched on applied, in order. The words are
    /// matched exactly, capitals included.
    func apply(to text: String, scopes: Set<TextReplacement.Scope>) -> String {
        guard !isEmpty, !text.isEmpty else { return text }
        var result = text
        for rule in self where rule.enabled && scopes.contains(rule.scope) && !rule.find.isEmpty {
            result = result.replacingOccurrences(of: rule.find, with: rule.replace)
        }
        return result
    }

    /// The text with every rule of the given scopes that is switched on applied, as `apply(to:scopes:)` and
    /// `Block.applying` make it, and where each place of it came from in `text` (`ReplacementMap`).
    func applyMapped(to text: String, scopes: Set<TextReplacement.Scope>) -> (text: String, map: ReplacementMap) {
        guard !isEmpty, !text.isEmpty else { return (text, .identity) }
        var result = text
        var steps: [ReplacementMap.Step] = []
        for rule in self where rule.enabled && scopes.contains(rule.scope) && !rule.find.isEmpty {
            // The matches found the way `[TextRun].replacing` finds them, in the text the rule sees.
            var edits: [ReplacementMap.Edit] = []
            var from = result.startIndex
            while from < result.endIndex, let found = result.range(of: rule.find, range: from..<result.endIndex) {
                guard !found.isEmpty else { break }
                edits.append(ReplacementMap.Edit(
                    range: result.utf16.distance(from: result.startIndex, to: found.lowerBound)
                        ..< result.utf16.distance(from: result.startIndex, to: found.upperBound),
                    length: rule.replace.utf16.count))
                from = found.upperBound
            }
            guard !edits.isEmpty else { continue }
            let all = [UInt16](result.utf16)
            var units: [UInt16] = []
            units.reserveCapacity(all.count)
            var position = 0
            for edit in edits {
                units.append(contentsOf: all[position..<edit.range.lowerBound])
                units.append(contentsOf: rule.replace.utf16)
                position = edit.range.upperBound
            }
            units.append(contentsOf: all[position...])
            result = String(decoding: units, as: UTF16.self)
            steps.append(ReplacementMap.Step(edits: edits, before: all.count, after: units.count))
        }
        return (result, ReplacementMap(steps: steps))
    }

    /// Where each place of `text` with the rules of `scopes` applied came from in `text`.
    func replacementMap(of text: String, scopes: Set<TextReplacement.Scope>) -> ReplacementMap {
        guard contains(where: { $0.enabled && scopes.contains($0.scope) && !$0.find.isEmpty }) else { return .identity }
        return applyMapped(to: text, scopes: scopes).map
    }
}

/// Where the places of a text went when rules replaced words in it: an offset in the replaced text is found in
/// the text before the rules, and back, in UTF-16 units. A place inside a replacement is its start, or with `end` its
/// end, so a span over replaced words keeps them whole. Places past the text are taken as its end.
public struct ReplacementMap: Equatable, Sendable {
    struct Edit: Equatable, Sendable {
        /// The words matched, in the text the rule saw.
        var range: Range<Int>
        /// The length of what replaced them.
        var length: Int
    }

    /// One rule's matches, and the length of the text before and after it.
    struct Step: Equatable, Sendable {
        var edits: [Edit]
        var before: Int
        var after: Int
    }

    var steps: [Step]

    /// No rule changed the text: every place is where it was.
    public static let identity = ReplacementMap(steps: [])

    public var isIdentity: Bool { steps.isEmpty }

    /// The place in the text before the rules of a place in the replaced text.
    public func source(of offset: Int, end: Bool = false) -> Int {
        var place = offset
        for step in steps.reversed() {
            place = min(max(place, 0), step.after)
            var delta = 0
            var mapped: Int?
            for edit in step.edits {
                let start = edit.range.lowerBound + delta
                if place < start { mapped = place - delta; break }
                if place < start + edit.length {
                    mapped = place == start || !end ? edit.range.lowerBound : edit.range.upperBound
                    break
                }
                delta += edit.length - edit.range.count
            }
            place = mapped ?? place - delta
        }
        return place
    }

    /// The place in the replaced text of a place in the text before the rules.
    public func result(of offset: Int, end: Bool = false) -> Int {
        var place = offset
        for step in steps {
            place = min(max(place, 0), step.before)
            var delta = 0
            var mapped: Int?
            for edit in step.edits {
                if place <= edit.range.lowerBound { mapped = place + delta; break }
                if place < edit.range.upperBound {
                    mapped = edit.range.lowerBound + delta + (end ? edit.length : 0)
                    break
                }
                delta += edit.length - edit.range.count
            }
            place = mapped ?? place + delta
        }
        return place
    }
}

extension Array where Element == TextRun {
    /// Every occurrence of `find` in the paragraph's text as the reader sees it, replaced by `replacement`.
    func replacing(_ find: String, with replacement: String) -> [TextRun] {
        guard !find.isEmpty, !isEmpty else { return self }
        let joined = map(\.text).joined()
        guard !joined.isEmpty else { return self }
        // The matches as UTF-16 offsets into the paragraph, found the way a single string always was.
        var matches: [Range<Int>] = []
        var from = joined.startIndex
        while from < joined.endIndex, let found = joined.range(of: find, range: from..<joined.endIndex) {
            guard !found.isEmpty else { break }
            matches.append(joined.utf16.distance(from: joined.startIndex, to: found.lowerBound)
                ..< joined.utf16.distance(from: joined.startIndex, to: found.upperBound))
            from = found.upperBound
        }
        guard !matches.isEmpty else { return self }
        var result = self
        var start = 0, next = 0
        for index in indices {
            let text = self[index].text
            let units = [UInt16](text.utf16)
            let end = start + units.count
            var kept: [UInt16] = []
            kept.reserveCapacity(units.count)
            var position = start
            while position < end {
                while next < matches.count, matches[next].upperBound <= position { next += 1 }
                if next < matches.count, matches[next].contains(position) {
                    if matches[next].lowerBound == position { kept.append(contentsOf: replacement.utf16) }
                    position = Swift.min(matches[next].upperBound, end)
                } else {
                    let stop = next < matches.count ? Swift.min(matches[next].lowerBound, end) : end
                    kept.append(contentsOf: units[(position - start)..<(stop - start)])
                    position = stop
                }
            }
            if kept != units { result[index].text = String(decoding: kept, as: UTF16.self) }
            start = end
        }
        return result
    }
}

public extension Block {
    fileprivate func applying(activeRules: [TextReplacement]) -> Block {
        switch self {
        case .heading(let runs, let level, let style):
            guard !runs.isEmpty else { return self }
            var runs = runs
            for rule in activeRules { runs = runs.replacing(rule.find, with: rule.replace) }
            return .heading(runs, level: level, style: style)
        case .paragraph(let runs, let style):
            guard !runs.isEmpty else { return self }
            var runs = runs
            for rule in activeRules { runs = runs.replacing(rule.find, with: rule.replace) }
            return .paragraph(runs, style: style)
        case .image, .separator, .blank:
            return self
        }
    }

    /// The block with the book's rules for the page applied to its words. Everything that reads the text, from
    /// the page to the voice and the search, works on this, so they all see the same words in the same places.
    func applying(_ rules: [TextReplacement]) -> Block {
        guard !rules.isEmpty else { return self }
        switch self {
        case .heading, .paragraph:
            let active = rules.active(for: [.book])
            guard !active.isEmpty else { return self }
            return applying(activeRules: active)
        case .image, .separator, .blank:
            return self
        }
    }
}

public extension Array where Element == Block {
    /// The blocks with the book's active page rules applied once across the chapter, returning `self` in O(1)
    /// when no book rule is active.
    func applying(_ rules: [TextReplacement]) -> [Block] {
        guard !isEmpty, !rules.isEmpty else { return self }
        let active = rules.active(for: [.book])
        guard !active.isEmpty else { return self }
        return map { $0.applying(activeRules: active) }
    }
}
