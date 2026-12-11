import Foundation

@MainActor
enum LibraryChecks {
    static func run(_ root: URL) async throws {
        let directory = root.appending(path: "library-checks", directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await checkIndexProtection(in: directory)
    }

    private static func checkIndexProtection(in directory: URL) async throws {
        let inputs = [
            #"{"version":1,"sources":[],"files":[{"incompatible":true}]}"#,
            #"{"version":8}"#,
            "invalid"
        ]
        for (number, input) in inputs.enumerated() {
            let url = directory.appending(path: "invalid-\(number).json")
            let original = Data(input.utf8)
            try original.write(to: url)
            let store = LibraryStore(storageURL: url)
            let error = store.scanError
            ArchitectureCheck.require(error != nil, "Unreadable index reports a failure")
            await store.addSource(directory)
            await store.rescan(force: true)
            store.clearIndex()
            let saved = try Data(contentsOf: url)
            ArchitectureCheck.require(saved == original, "Index rejected on load survives subsequent writes")
            ArchitectureCheck.require(store.scanError == error && store.sources.isEmpty,
                                      "Blocked writes preserve the original error without registering unsaved sources")
        }
        let parentFile = directory.appending(path: "blocked-parent")
        try Data().write(to: parentFile)
        let blocked = LibraryStore(storageURL: parentFile.appending(path: "library.json"))
        ArchitectureCheck.require(blocked.scanError != nil, "An inaccessible path is not a new library")
    }
}
