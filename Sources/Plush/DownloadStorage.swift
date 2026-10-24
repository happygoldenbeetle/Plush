import Foundation

/// Compatible with the completed-media manifests written by build 189.
struct DownloadLocation: Codable, Equatable, Sendable {
    let components: [String]
    let entry: String
    let files: [String: Int64]
}

struct DownloadPublication: Codable, Sendable {
    let attempt: UUID
    let location: DownloadLocation
}

enum DownloadStorage {
    static let missingMessage = "The downloaded file is missing. Download this title again."

    static func directory(_ components: [String], documents: URL) throws -> URL {
        guard components.count >= 2, components.count <= 8, !components.contains(where: { $0.isEmpty || $0.utf8.count > 240 }),
              ["Movies", "Shows"].contains(components[0]) else { throw StreamFailure("Invalid saved download folder.") }
        var folder = documents.standardizedFileURL
        for part in [""] + components {
            if !part.isEmpty {
                guard part != ".", !part.contains(".."), !part.contains("/"), !part.contains("\\"),
                      !part.contains(":"), part.rangeOfCharacter(from: .controlCharacters) == nil else { throw StreamFailure("Invalid saved download folder.") }
                folder.appendPathComponent(part, isDirectory: true)
            }
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: folder.path)) == nil else { throw StreamFailure("Invalid saved download folder.") }
        }
        return folder
    }

    static func receipt(_ url: URL, attempt: UUID) -> DownloadLocation? {
        guard DownloadFiles.size(url) <= 4 * 1024 * 1024,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil,
              let data = try? Data(contentsOf: url),
              let publication = try? JSONDecoder().decode(DownloadPublication.self, from: data),
              publication.attempt == attempt else { return nil }
        return publication.location
    }

    static func validate(_ location: DownloadLocation, documents: URL) throws {
        let folder = try directory(location.components, documents: documents)
        guard location.files[location.entry] != nil, !location.files.isEmpty, location.files.count <= 25_000 else { throw StreamFailure(missingMessage) }
        // The entry gets the full location checks. The rest are matched against one listing of
        // the folder: looking up a film's thousands of segments one by one held up playing it by
        // a second or two. A listing only has the folder's own entries, so no name can reach outside.
        _ = try DownloadFiles.file(location.entry, in: folder)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var found: [String: Int64] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) {
            guard let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            found[file.lastPathComponent] = Int64(values.fileSize ?? 0)
        }
        for (name, expected) in location.files {
            guard expected > 0, DownloadFiles.isSafeName(name), found[name] == expected else { throw StreamFailure(missingMessage) }
        }
    }

    /// Delete only owned media files, preserving any unrelated Files-app content.
    static func remove(_ location: DownloadLocation, documents: URL) {
        guard let folder = try? directory(location.components, documents: documents) else { return }
        for name in location.files.keys {
            guard let file = try? DownloadFiles.file(name, in: folder),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            try? FileManager.default.removeItem(at: file)
        }
        if (try? FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty) == true {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
