import Foundation

struct ReplicaExchange: Sendable {
    let validateFolder: @Sendable (URL) throws -> Void

    init(validateFolder: @escaping @Sendable (URL) throws -> Void = { try Self.requireICloud($0) }) {
        self.validateFolder = validateFolder
    }

    static func requireICloud(_ folder: URL) throws {
        let resource = try folder.resourceValues(forKeys: [.isUbiquitousItemKey, .isDirectoryKey])
        guard resource.isUbiquitousItem == true, resource.isDirectory == true else {
            throw DaystrideError.invalidFolder
        }
    }

    func read(folder: URL) throws -> [Replica] {
        try validateFolder(folder)
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey], options: [])
        var results: [Replica] = []
        for entry in entries {
            let name = entry.lastPathComponent
            // Some iCloud Drive providers expose an undownloaded placeholder as a hidden .icloud stub.
            if name.hasPrefix(".daystride-"), name.hasSuffix(".json.icloud") {
                let logicalName = String(name.dropFirst().dropLast(".icloud".count))
                try FileManager.default.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(logicalName))
                throw DaystrideError.downloadPending
            }
            guard name.hasPrefix("daystride-"), entry.pathExtension == "json" else { continue }
            let values = try entry.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            if values.isUbiquitousItem == true && values.ubiquitousItemDownloadingStatus == .notDownloaded {
                try FileManager.default.startDownloadingUbiquitousItem(at: entry)
                throw DaystrideError.downloadPending
            }
            var coordinatorError: NSError?
            var decoded: Result<Replica, Error>?
            NSFileCoordinator().coordinate(readingItemAt: entry, options: [], error: &coordinatorError) { url in
                decoded = Result {
                    let replica = try JSONDecoder().decode(Replica.self, from: Data(contentsOf: url))
                    try replica.validate()
                    guard url.lastPathComponent == filename(for: replica.deviceID) else { throw DaystrideError.invalidData }
                    return replica
                }
            }
            if let coordinatorError { throw coordinatorError }
            guard let decoded else { throw DaystrideError.invalidData }
            results.append(try decoded.get())
        }
        return results
    }

    func write(_ replica: Replica, folder: URL) throws {
        try validateFolder(folder)
        try replica.validate()
        let target = folder.appendingPathComponent(filename(for: replica.deviceID))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(replica)
        var coordinatorError: NSError?
        var written: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinatorError) { url in
            written = Result { try data.write(to: url, options: .atomic) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let written else { throw DaystrideError.invalidData }
        try written.get()
    }

    func filename(for device: UUID) -> String {
        "daystride-\(device.uuidString.lowercased()).json"
    }
}
