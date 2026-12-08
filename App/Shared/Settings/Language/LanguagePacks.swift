import Foundation
import Library
import Observation
import Translations

/// The language packs on this device and the one in use. A pack's translations are put in front of the app's
/// own: the app's bundle looks a string up in the pack first, and keeps its own translation for what the pack
/// leaves out. The views are made again when the pack changes, so every string shows in the new language.
@MainActor @Observable
final class LanguagePacks {
    static let shared = LanguagePacks()

    /// The packs, by language, in the order of their names.
    private(set) var packs: [LanguagePack] = []
    /// The language of the pack in use; nil for the app's own languages.
    private(set) var active: String?
    /// Changes with every switch, so the windows are made again with the new strings.
    private(set) var revision = 0

    private let folder: URL
    private let defaults = UserDefaults.standard
    private static let activeKey = "language.pack"

    init(folder: URL = StorageFolder.base.appending(path: "LanguagePacks", directoryHint: .isDirectory)) {
        self.folder = folder
        load()
        active = defaults.string(forKey: Self.activeKey).flatMap { code in packs.contains { $0.language == code } ? code : nil }
        apply()
    }

    /// The app's strings, by their English text: what a pack can translate.
    static let keys: Set<String> = {
        var keys = Set<String>()
        for (name, kind) in [("Localizable", "strings"), ("Localizable", "stringsdict")] {
            if let url = Bundle.main.url(forResource: name, withExtension: kind, subdirectory: nil, localization: "en"),
               let table = NSDictionary(contentsOf: url) as? [String: Any] {
                keys.formUnion(table.keys)
            }
        }
        return keys
    }()

    var activePack: LanguagePack? { packs.first { $0.language == active } }

    func review(_ pack: LanguagePack) -> PackReview { pack.review(against: Self.keys) }

    /// Adds a pack from a file, replacing one of the same language.
    @discardableResult
    func install(from url: URL) throws -> LanguagePack {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let pack = try LanguagePack.decode(Data(contentsOf: url))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try pack.encoded().write(to: file(for: pack.language), options: .atomic)
        load()
        if active == pack.language { apply() }
        return pack
    }

    func remove(_ language: String) {
        try? FileManager.default.removeItem(at: file(for: language))
        load()
        if active == language { use(nil) }
    }

    /// Puts a pack in use, or none.
    func use(_ language: String?) {
        active = language
        defaults.set(language, forKey: Self.activeKey)
        apply()
    }

    /// A pack to translate: every string with its English text.
    func template(language: String, name: String) throws -> Data {
        try LanguagePack.template(language: language, name: name, keys: Self.keys.sorted()).encoded()
    }

    private func file(for language: String) -> URL {
        let safe = language.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return folder.appending(path: "\(safe.isEmpty ? "pack" : safe).json")
    }

    private func load() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        packs = files.filter { $0.pathExtension == "json" }
            .compactMap { try? LanguagePack.decode(Data(contentsOf: $0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func apply() {
        PackBundle.install(activePack?.usable() ?? [:], language: activePack?.language)
        revision += 1
    }
}

/// The app's bundle with a language pack in front of its own strings. SwiftUI's `Text` and `AttributedString(localized:)`
/// resolve through `_localizedStringNoCacheNoMarkdownParsingForKey:…` and
/// `localizedAttributedStringForKey:value:table:localization:`, `String(localized:)` through
/// `_localizedStringForKey:value:table:localizations:` and older code through the plain lookup, so each checks the
/// pack first and falls back to `Bundle`'s own implementation.
nonisolated final class PackBundle: Bundle, @unchecked Sendable {
    nonisolated(unsafe) private static var table: [String: String] = [:]
    nonisolated(unsafe) private static var packLanguage: String?
    private static let lock = NSLock()

    private typealias StringsLookup = @convention(c) (AnyObject, Selector, NSString, NSString?, NSString?, AnyObject?) -> NSString
    private typealias AttributedLookup = @convention(c) (AnyObject, Selector, NSString, NSString?, NSString?, AnyObject?) -> NSAttributedString
    private typealias NoCacheLookup = @convention(c) (
        AnyObject, Selector, NSString, NSString?, NSString?, AnyObject?,
        UnsafeMutablePointer<NSString?>?, UnsafeMutablePointer<AnyObject?>?
    ) -> NSString

    private static let attributedSelector = NSSelectorFromString("localizedAttributedStringForKey:value:table:localization:")
    private static let swiftSelector = NSSelectorFromString("_localizedStringForKey:value:table:localizations:")
    private static let noCacheSelector = NSSelectorFromString(
        "_localizedStringNoCacheNoMarkdownParsingForKey:value:table:bundleLocalizations:localization:formatSpecifierConfiguration:"
    )

    /// `Bundle`'s original method implementations, cached once before `Bundle.main` is subclassed.
    private static let swiftBase: StringsLookup? = original(swiftSelector, as: StringsLookup.self)
    private static let attributedBase: AttributedLookup? = original(attributedSelector, as: AttributedLookup.self)
    private static let noCacheBase: NoCacheLookup? = original(noCacheSelector, as: NoCacheLookup.self)

    private static func original<T>(_ selector: Selector, as type: T.Type) -> T? {
        guard let method = class_getInstanceMethod(Bundle.self, selector) else { return nil }
        return unsafeBitCast(method_getImplementation(method), to: type)
    }

    static func install(_ strings: [String: String], language: String? = nil) {
        if strings.isEmpty, !(Bundle.main is PackBundle) { return }
        _ = (swiftBase, attributedBase, noCacheBase)
        lock.withLock {
            table = strings
            packLanguage = strings.isEmpty ? nil : language
        }
        if !(Bundle.main is PackBundle) { object_setClass(Bundle.main, PackBundle.self) }
    }

    private static func lookup(_ key: String, _ tableName: String?) -> (value: String, language: String?)? {
        guard tableName == nil || tableName == "Localizable" else { return nil }
        return lock.withLock { table[key].map { ($0, packLanguage) } }
    }

    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        Self.lookup(key, tableName)?.value ?? super.localizedString(forKey: key, value: value, table: tableName)
    }

    override func __localizedString(forKey key: String, value: String?, table tableName: String?, localizations: [String]) -> String {
        Self.lookup(key, tableName)?.value ?? super.__localizedString(forKey: key, value: value, table: tableName, localizations: localizations)
    }

    /// `String(localized:)` resolves here.
    @objc(_localizedStringForKey:value:table:localizations:)
    func packSwiftString(forKey key: NSString, value: NSString?, table tableName: NSString?, localizations: AnyObject?) -> NSString {
        if let found = Self.lookup(key as String, tableName as String?)?.value { return found as NSString }
        guard let base = Self.swiftBase else { return key }
        return base(self, Self.swiftSelector, key, value, tableName, localizations)
    }

    @objc(localizedAttributedStringForKey:value:table:localization:)
    func packAttributedString(forKey key: NSString, value: NSString?, table tableName: NSString?, localization: AnyObject?) -> NSAttributedString {
        if let found = Self.lookup(key as String, tableName as String?)?.value { return NSAttributedString(string: found) }
        guard let base = Self.attributedBase else { return NSAttributedString(string: key as String) }
        return base(self, Self.attributedSelector, key, value, tableName, localization)
    }

    /// SwiftUI `Text` with interpolations or Markdown and `AttributedString(localized:)` resolve here.
    @objc(_localizedStringNoCacheNoMarkdownParsingForKey:value:table:bundleLocalizations:localization:formatSpecifierConfiguration:)
    func packNoCacheString(
        forKey key: NSString, value: NSString?, table tableName: NSString?, bundleLocalizations: AnyObject?,
        localization: UnsafeMutablePointer<NSString?>?, formatSpecifierConfiguration: UnsafeMutablePointer<AnyObject?>?
    ) -> NSString {
        if let found = Self.lookup(key as String, tableName as String?) {
            if let localization, let lang = found.language { localization.pointee = lang as NSString }
            return found.value as NSString
        }
        guard let base = Self.noCacheBase else { return key }
        return base(self, Self.noCacheSelector, key, value, tableName, bundleLocalizations, localization, formatSpecifierConfiguration)
    }
}
