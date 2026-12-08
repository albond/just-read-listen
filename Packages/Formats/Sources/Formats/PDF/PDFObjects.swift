import CoreGraphics
import Foundation

/// Small readers for the objects of a PDF file as CoreGraphics hands them out: dictionaries, arrays, strings,
/// names and numbers, each nil when the key is missing or holds something else.
enum PDFObjects {
    static func dictionary(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(dictionary, key, &value) ? value : nil
    }

    static func array(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFArrayRef? {
        var value: CGPDFArrayRef?
        return CGPDFDictionaryGetArray(dictionary, key, &value) ? value : nil
    }

    static func object(_ dictionary: CGPDFDictionaryRef, _ key: String) -> CGPDFObjectRef? {
        var value: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dictionary, key, &value) ? value : nil
    }

    static func string(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(dictionary, key, &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    static func name(_ dictionary: CGPDFDictionaryRef, _ key: String) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }

    static func integer(_ dictionary: CGPDFDictionaryRef, _ key: String) -> Int? {
        var value: CGPDFInteger = 0
        return CGPDFDictionaryGetInteger(dictionary, key, &value) ? Int(value) : nil
    }

    static func count(_ array: CGPDFArrayRef) -> Int { CGPDFArrayGetCount(array) }

    static func object(_ array: CGPDFArrayRef, _ index: Int) -> CGPDFObjectRef? {
        var value: CGPDFObjectRef?
        return CGPDFArrayGetObject(array, index, &value) ? value : nil
    }

    static func dictionary(_ array: CGPDFArrayRef, _ index: Int) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFArrayGetDictionary(array, index, &value) ? value : nil
    }

    static func integer(_ array: CGPDFArrayRef, _ index: Int) -> Int? {
        var value: CGPDFInteger = 0
        return CGPDFArrayGetInteger(array, index, &value) ? Int(value) : nil
    }

    static func dictionary(_ object: CGPDFObjectRef) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFObjectGetValue(object, .dictionary, &value) ? value : nil
    }

    static func array(_ object: CGPDFObjectRef) -> CGPDFArrayRef? {
        var value: CGPDFArrayRef?
        return CGPDFObjectGetValue(object, .array, &value) ? value : nil
    }

    static func integer(_ object: CGPDFObjectRef) -> Int? {
        var value: CGPDFInteger = 0
        return CGPDFObjectGetValue(object, .integer, &value) ? Int(value) : nil
    }

    static func name(_ object: CGPDFObjectRef) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFObjectGetValue(object, .name, &value), let value else { return nil }
        return String(cString: value)
    }

    /// A string object's bytes as they are in the file, the way name trees compare their keys.
    static func bytes(_ object: CGPDFObjectRef) -> Data? {
        var value: CGPDFStringRef?
        guard CGPDFObjectGetValue(object, .string, &value), let value else { return nil }
        return bytes(value)
    }

    static func bytes(_ string: CGPDFStringRef) -> Data {
        guard let start = CGPDFStringGetBytePtr(string) else { return Data() }
        return Data(bytes: start, count: CGPDFStringGetLength(string))
    }

    /// A value of a page that it may take from the page tree above it (`Resources`, `Rotate`, the boxes).
    static func inherited(_ page: CGPDFDictionaryRef, _ key: String) -> CGPDFObjectRef? {
        var node: CGPDFDictionaryRef? = page
        var depth = 0
        while let current = node, depth < 64 {
            if let found = object(current, key) { return found }
            node = dictionary(current, "Parent")
            depth += 1
        }
        return nil
    }

    /// Every entry of a number tree (page labels) or a name tree (named destinations), leaves in order. Broken
    /// trees that loop or go too deep are cut short.
    static func treeLeaves(_ root: CGPDFDictionaryRef, entries key: String, limit: Int = 100_000,
                           _ visit: (CGPDFObjectRef, CGPDFObjectRef) -> Void) {
        var seen = Set<CGPDFDictionaryRef>()
        var count = 0
        func walk(_ node: CGPDFDictionaryRef, depth: Int) {
            guard depth < 32, seen.insert(node).inserted else { return }
            if let entries = array(node, key) {
                var index = 0
                while index + 1 < Self.count(entries), count < limit {
                    if let k = object(entries, index), let v = object(entries, index + 1) {
                        visit(k, v)
                        count += 1
                    }
                    index += 2
                }
            }
            if let kids = array(node, "Kids") {
                for index in 0..<Self.count(kids) where count < limit {
                    if let kid = dictionary(kids, index) { walk(kid, depth: depth + 1) }
                }
            }
        }
        walk(root, depth: 0)
    }
}
