import Foundation

enum ApplicationMetadata {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MUZIKA?"
    static let licenseURL = Bundle.main.url(forResource: "LICENSE", withExtension: nil)
    static let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
}
