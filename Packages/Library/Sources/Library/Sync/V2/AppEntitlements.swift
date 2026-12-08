import Foundation
#if canImport(MachO)
import MachO
#endif

/// The iCloud entitlements a copy of the app was built with, for the checks that keep a build without iCloud away
/// from CloudKit and the key-value store: both stop the app when it is not entitled to them.
///
/// In the simulator the system takes the entitlements from the `__TEXT,__entitlements` section Xcode links into the
/// main executable of a signed build; a build made with `CODE_SIGNING_ALLOWED=NO` has no such section.
public struct AppEntitlements: Sendable, Equatable {
    /// The services of `com.apple.developer.icloud-services`, such as "CloudKit" and "CloudDocuments".
    public var iCloudServices: [String]
    /// `com.apple.developer.ubiquity-kvstore-identifier`, empty when absent.
    public var keyValueStore: String

    public init(iCloudServices: [String] = [], keyValueStore: String = "") {
        self.iCloudServices = iCloudServices
        self.keyValueStore = keyValueStore
    }

    /// The entitlements of a property list (XML or binary); nil when the data is not one.
    public init?(plist data: Data) {
        guard !data.isEmpty,
              let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        iCloudServices = dictionary["com.apple.developer.icloud-services"] as? [String] ?? []
        keyValueStore = dictionary["com.apple.developer.ubiquity-kvstore-identifier"] as? String ?? ""
    }

    public var allowsCloudKit: Bool { iCloudServices.contains("CloudKit") }
    public var allowsKeyValueStore: Bool { !keyValueStore.isEmpty }

    /// The entitlements linked into this process's main executable; nil when it has none (an unsigned simulator
    /// build, a command-line tool, a test runner).
    public static let linked: AppEntitlements? = linkedSection().flatMap { AppEntitlements(plist: $0) }

    /// The bytes of the main executable's `__TEXT,__entitlements` section.
    static func linkedSection() -> Data? {
        #if canImport(MachO)
        for index in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(index), header.pointee.filetype == UInt32(MH_EXECUTE) else { continue }
            var size: UInt = 0
            let bytes = header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
                getsectiondata($0, "__TEXT", "__entitlements", &size)
            }
            guard let bytes, size > 0 else { return nil }
            return Data(bytes: bytes, count: Int(size))
        }
        #endif
        return nil
    }
}
