import Foundation

/// Compares version strings the way release tags are written.
public enum ReleaseVersion {
    /// Without a leading "v" or "V": "v1.2.0" is "1.2.0".
    public static func trimmed(_ tag: String) -> String {
        let text = tag.trimmingCharacters(in: .whitespaces)
        return text.hasPrefix("v") || text.hasPrefix("V") ? String(text.dropFirst()) : text
    }

    /// Whether `candidate` is newer than `installed`.
    public static func isNewer(_ candidate: String, than installed: String) -> Bool {
        compare(candidate, installed) == .orderedDescending
    }

    /// Semantic versions: "0.4.10" is newer than "0.4.9", "0.5.0" newer than "0.5.0-rc.1", "1.2" the same as
    /// "1.2.0", "1.2a" newer than "1.0" and distinct from "1.2", and "0.5.0-rc10" newer than "0.5.0-rc2".
    /// A leading "v" and build metadata ("+abc") are ignored.
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let (x, y) = (parse(a), parse(b))
        let zero = CoreSegment(number: "0", suffix: "")
        for i in 0..<max(x.core.count, y.core.count) {
            let p = i < x.core.count ? x.core[i] : zero
            let q = i < y.core.count ? y.core[i] : zero
            let cmp = compareCore(p, q)
            if cmp != .orderedSame { return cmp }
        }
        // A release outranks its pre-releases.
        if x.pre.isEmpty != y.pre.isEmpty { return x.pre.isEmpty ? .orderedDescending : .orderedAscending }
        for i in 0..<max(x.pre.count, y.pre.count) {
            guard i < x.pre.count else { return .orderedAscending }
            guard i < y.pre.count else { return .orderedDescending }
            let cmp = compareIdentifier(x.pre[i], y.pre[i])
            if cmp != .orderedSame { return cmp }
        }
        return .orderedSame
    }

    // MARK: Parsing & comparison

    private struct CoreSegment {
        /// Leading ASCII digits, or nil when the segment starts with a non-digit.
        let number: String?
        /// Trailing non-numeric (or mixed) suffix, e.g. `"a"` in `"2a"`.
        let suffix: String
    }

    private enum Token {
        case number(String)
        case text(String)
    }

    private static func parse(_ version: String) -> (core: [CoreSegment], pre: [String]) {
        var text = trimmed(version)
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }
        let parts = text.split(separator: "-", maxSplits: 1).map(String.init)
        let core = (parts.first ?? "").split(separator: ".").map { segment -> CoreSegment in
            let digitsEnd = segment.firstIndex(where: { !($0.isASCII && $0.isNumber) }) ?? segment.endIndex
            if digitsEnd == segment.startIndex {
                return CoreSegment(number: nil, suffix: String(segment))
            }
            return CoreSegment(number: String(segment[..<digitsEnd]), suffix: String(segment[digitsEnd...]))
        }
        let pre = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
        return (core, pre)
    }

    private static func compareCore(_ a: CoreSegment, _ b: CoreSegment) -> ComparisonResult {
        switch (a.number, b.number) {
        case let (m?, n?):
            let numCmp = compareDigits(m, n)
            if numCmp != .orderedSame { return numCmp }
        case (.some, nil):
            return .orderedDescending
        case (nil, .some):
            return .orderedAscending
        case (nil, nil):
            break
        }
        return compareNatural(a.suffix, b.suffix)
    }

    /// Compares two prerelease dot-separated identifiers: pure numeric < alphanumeric (SemVer), and embedded
    /// numeric runs are compared numerically (`"rc2" < "rc10"`).
    private static func compareIdentifier(_ a: String, _ b: String) -> ComparisonResult {
        if a == b { return .orderedSame }
        let aNumeric = !a.isEmpty && a.allSatisfy { $0.isASCII && $0.isNumber }
        let bNumeric = !b.isEmpty && b.allSatisfy { $0.isASCII && $0.isNumber }
        switch (aNumeric, bNumeric) {
        case (true, true): return compareDigits(a, b)
        case (true, false): return .orderedAscending
        case (false, true): return .orderedDescending
        case (false, false): return compareNatural(a, b)
        }
    }

    private static func compareNatural(_ a: String, _ b: String) -> ComparisonResult {
        if a == b { return .orderedSame }
        let lhs = tokenize(a)
        let rhs = tokenize(b)
        for i in 0..<max(lhs.count, rhs.count) {
            guard i < lhs.count else { return .orderedAscending }
            guard i < rhs.count else { return .orderedDescending }
            switch (lhs[i], rhs[i]) {
            case let (.number(m), .number(n)):
                let cmp = compareDigits(m, n)
                if cmp != .orderedSame { return cmp }
            case let (.text(s), .text(t)):
                if s != t { return s < t ? .orderedAscending : .orderedDescending }
            case (.number, .text):
                return .orderedAscending
            case (.text, .number):
                return .orderedDescending
            }
        }
        return .orderedSame
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            let isDigit = text[index].isASCII && text[index].isNumber
            var end = text.index(after: index)
            while end < text.endIndex, (text[end].isASCII && text[end].isNumber) == isDigit {
                end = text.index(after: end)
            }
            let slice = String(text[index..<end])
            tokens.append(isDigit ? .number(slice) : .text(slice))
            index = end
        }
        return tokens
    }

    /// Compares two non-empty ASCII digit strings numerically without integer overflow.
    private static func compareDigits(_ a: String, _ b: String) -> ComparisonResult {
        let sa = a.drop(while: { $0 == "0" })
        let sb = b.drop(while: { $0 == "0" })
        if sa.count != sb.count { return sa.count < sb.count ? .orderedAscending : .orderedDescending }
        if sa != sb { return sa < sb ? .orderedAscending : .orderedDescending }
        return .orderedSame
    }
}
