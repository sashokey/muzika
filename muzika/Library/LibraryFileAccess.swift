import Foundation

nonisolated struct LibraryFolderSelection {
    private var leases: [SecurityScopeLease] = []
    private(set) var sources: [LibrarySource] = []
    private(set) var error: String?

    init(_ urls: [URL], excluding registered: [LibrarySource]) {
        var paths = Set(registered.map(\.url.path))
        for url in urls {
            guard url.isFileURL, let lease = SecurityScopeLease(url: url),
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                error = String(localized: "Select a readable local folder.")
                continue
            }
            guard paths.insert(lease.canonicalURL.path).inserted else { continue }
            leases.append(lease)
            sources.append(LibrarySource(url: url, lease: lease))
        }
    }
}
