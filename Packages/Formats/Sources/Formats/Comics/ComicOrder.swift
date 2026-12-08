import Foundation

/// The order of a comic book's pages: by path, folder by folder, with runs of digits compared as numbers and
/// letters without regard to case, so "page 2" comes before "page 10" and "Chapter 9/" before "Chapter 10/".
enum ComicOrder {
    static func ascending(_ a: String, _ b: String) -> Bool {
        let left = a.split(separator: "/"), right = b.split(separator: "/")
        for (x, y) in zip(left, right) {
            let order = compare(x, y)
            if order != .orderedSame { return order == .orderedAscending }
        }
        if left.count != right.count { return left.count < right.count }
        return a < b
    }

    /// Compares two names part by part: digits as numbers, the rest letter by letter ignoring case.
    static func compare<S: StringProtocol>(_ a: S, _ b: S) -> ComparisonResult {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        var i = 0, j = 0
        // Equal numbers written with different zeros ("01", "1") are told apart only when nothing else differs.
        var zeros: ComparisonResult = .orderedSame
        while i < x.count, j < y.count {
            if isDigit(x[i]), isDigit(y[j]) {
                let startI = i, startJ = j
                while i < x.count, isDigit(x[i]) { i += 1 }
                while j < y.count, isDigit(y[j]) { j += 1 }
                let numberX = trimmed(x[startI..<i]), numberY = trimmed(y[startJ..<j])
                if numberX.count != numberY.count { return numberX.count < numberY.count ? .orderedAscending : .orderedDescending }
                for (p, q) in zip(numberX, numberY) where p != q { return p.value < q.value ? .orderedAscending : .orderedDescending }
                if zeros == .orderedSame, i - startI != j - startJ {
                    zeros = i - startI > j - startJ ? .orderedAscending : .orderedDescending
                }
                continue
            }
            let p = folded(x[i]), q = folded(y[j])
            if p != q { return p < q ? .orderedAscending : .orderedDescending }
            i += 1
            j += 1
        }
        if i < x.count || j < y.count { return i < x.count ? .orderedDescending : .orderedAscending }
        return zeros
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 48 && scalar.value <= 57 }

    private static func trimmed(_ digits: ArraySlice<Unicode.Scalar>) -> ArraySlice<Unicode.Scalar> {
        let first = digits.firstIndex { $0.value != 48 } ?? digits.endIndex
        return first == digits.endIndex ? digits.suffix(1) : digits[first...]
    }

    private static func folded(_ scalar: Unicode.Scalar) -> UInt32 {
        let lower = scalar.properties.lowercaseMapping.unicodeScalars
        return lower.count == 1 ? lower.first!.value : scalar.value
    }

    /// The file is a page: a picture that is not in a resource fork folder, not hidden, not a thumbnail.
    static func isPage(_ entry: ComicEntry) -> Bool {
        guard ComicImage.isPicture(entry.name) else { return false }
        for part in entry.path.split(separator: "/") {
            if part.hasPrefix(".") || part == "__MACOSX" { return false }
            let lower = part.lowercased()
            if lower == "thumbs" || lower == "thumbnails" || lower == ".thumbnails" { return false }
        }
        return true
    }
}
