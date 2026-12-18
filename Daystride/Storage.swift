import Foundation

struct SnapshotStore: Sendable {
    var directory: URL
    var file: URL { directory.appendingPathComponent("Daystride.json") }

    static func applicationSupport() -> Self {
        if let path = ProcessInfo.processInfo.environment["DAYSTRIDE_DATA_DIRECTORY"], !path.isEmpty {
            return Self(directory: URL(fileURLWithPath: path, isDirectory: true))
        }
        // The XCTest host launches the application before individual fixtures are created.
        if ProcessInfo.processInfo.environment["DAYSTRIDE_TEST_HOST"] == "1" {
            return Self(directory: FileManager.default.temporaryDirectory.appendingPathComponent("DaystrideTestHost-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return Self(directory: support.appendingPathComponent("Daystride", isDirectory: true))
    }

    func load(at date: Date = .now) throws -> Snapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        var snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        if try snapshot.migrateLegacySession(at: date) {
            try save(snapshot)
        }
        return snapshot
    }

    func save(_ snapshot: Snapshot) throws {
        try snapshot.validate()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(to: file, options: .atomic)
    }
}
