import Foundation

@MainActor
enum LibraryChecks {
    private static let shortWave = Data(base64Encoded:
        "UklGRkQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==")!
    static func run(_ root: URL) async throws {
        let directory = root.appending(path: "library-checks", directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await checkIndexProtection(in: directory)
        try await checkFolderSelection(in: directory)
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

    private static func checkFolderSelection(in directory: URL) async throws {
        let first = try makeFolder("one", in: directory)
        let second = try makeFolder("two", in: directory)
        let store = LibraryStore(storageURL: directory.appending(path: "selection.json"))
        await store.addSources([first, first.appending(path: "song.wav"), second, first])
        ArchitectureCheck.require(store.sources.map(\.url.path) == [first.path, second.path],
                                  "Multi-selection keeps each folder once and preserves order")
        ArchitectureCheck.require(store.tracks.count == 2 && Set(store.tracks.map(\.addedAt)).count == 1,
                                  "New tracks from one folder selection share one scan")
        ArchitectureCheck.require(store.scanError != nil, "A rejected item remains visible alongside accepted folders")
        let completed = store.lastCompletedScan
        await store.addSources([second, first])
        ArchitectureCheck.require(completed != nil && store.lastCompletedScan == completed,
                                  "An entirely duplicate selection starts no scan")
    }

    private static func makeFolder(_ name: String, in directory: URL) throws -> URL {
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try shortWave.write(to: folder.appending(path: "song.wav"))
        return folder
    }
}
