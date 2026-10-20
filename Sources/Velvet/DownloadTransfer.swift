import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// URLSession may hand us either a range body or a temporary file with its resumed prefix
/// already assembled. Keep those cases distinct so resumed bytes are never duplicated.
enum DownloadTransfer {
    struct Result: Sendable {
        let complete: Bool
        let bytes: Int64
        let expected: Int64
        let resumedFrom: Int64?
    }
    struct ContentRange {
        let start: Int64
        let end: Int64
        let total: Int64?
        init(_ value: String?) throws {
            let pattern = #"^bytes (\d+)-(\d+)/(\d+|\*)$"#
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let first = StreamTools.capture(pattern, in: value).flatMap(Int64.init),
                  let last = StreamTools.capture(pattern, in: value, group: 2).flatMap(Int64.init),
                  let length = StreamTools.capture(pattern, in: value, group: 3),
                  first >= 0, last >= first, last < Int64.max,
                  length == "*" || Int64(length).map({ $0 > last }) == true else {
                throw StreamFailure("The source returned an invalid Content-Range.")
            }
            start = first; end = last; total = Int64(length)
        }
    }

    static func partial(_ resource: DownloadPlan.Resource, directory: URL) throws -> URL {
        let url = try DownloadFiles.file(resource.name, in: directory).appendingPathExtension("partial")
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else {
            throw StreamFailure("Invalid partial download location.")
        }
        return url
    }

    static func requestRange(_ resource: DownloadPlan.Resource, saved: Int64) -> String? {
        guard saved > 0 else { return resource.byteRange?.header }
        if let range = resource.byteRange {
            guard saved < range.length else { return nil }
            return "bytes=\(range.offset + saved)-\(range.offset + range.length - 1)"
        }
        return "bytes=\(saved)-"
    }

    static func savedLength(_ resource: DownloadPlan.Resource, directory: URL) throws -> Int64 {
        let prefix = try partial(resource, directory: directory)
        let bytes = DownloadFiles.size(prefix)
        guard bytes > 0, let expected = try? String(contentsOf: prefix.appendingPathExtension("size"), encoding: .utf8),
              let total = Int64(expected), bytes < total, resource.byteRange.map({ $0.length == total }) ?? true else { return 0 }
        return bytes
    }

    static func removePartial(_ resource: DownloadPlan.Resource, directory: URL) throws {
        let prefix = try partial(resource, directory: directory)
        for url in [prefix, prefix.appendingPathExtension("size")] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Only the private staged/partial files are touched here. The manager commits a final
    /// file after validating the media and checking that the attempt is still current.
    static func receive(_ file: URL, resource: DownloadPlan.Resource, directory: URL,
                        status: Int, contentRange: String?, requestedRange: String? = nil,
                        resumedOffset: Int64? = nil) throws -> Result {
        let prefix = try partial(resource, directory: directory)
        if status == 200 {
            // The server ignored Range or the object changed: the body replaces the prefix.
            try DownloadFiles.normalizeRange(file, resource: resource, status: status, contentRange: nil)
            let bytes = DownloadFiles.size(file)
            return .init(complete: true, bytes: bytes, expected: bytes, resumedFrom: nil)
        }
        guard status == 206 else { throw StreamFailure("Unexpected download response: HTTP \(status).") }
        let range = try ContentRange(contentRange)
        let base = resource.byteRange?.offset ?? 0
        guard let expected = resource.byteRange?.length ?? range.total, expected > 0,
              base >= 0, !base.addingReportingOverflow(expected).overflow else {
            throw StreamFailure("The partial response has no usable total length.")
        }
        let limit = base + expected
        guard range.start >= base, range.end < limit,
              range.total.map({ $0 >= limit }) ?? true else {
            throw StreamFailure("The source returned a Content-Range outside the requested resource.")
        }
        var requestedStart = base
        if let requestedRange {
            let pattern = #"^bytes=(\d+)-(\d*)$"#
            guard let start = StreamTools.capture(pattern, in: requestedRange).flatMap(Int64.init), start >= base, start < limit,
                  let end = StreamTools.capture(pattern, in: requestedRange, group: 2),
                  end.isEmpty || Int64(end) == limit - 1 else {
                throw StreamFailure("Invalid requested download Range.")
            }
            requestedStart = start
        }
        let assembled = range.end - base + 1
        let bytes = DownloadFiles.size(file)
        let offset = range.start - base
        // A restored daemon task may expose its resume Range even though its temporary
        // file includes the whole resource. Prefer that complete prefix when it exists.
        let fileStart = bytes == assembled ? base : requestedStart
        guard range.start >= requestedStart, range.end >= requestedStart,
              bytes == range.end - fileStart + 1 else {
            throw StreamFailure("The partial response body does not match the requested Range or saved offset.")
        }
        if let resumedOffset, resumedOffset > 0, resumedOffset != range.start - requestedStart,
           !(fileStart == base && resumedOffset == offset) {
            throw StreamFailure("The resumed response does not match the saved offset.")
        }
        let saved = fileStart - base
        if saved > 0 {
            let previousTotal = try String(contentsOf: prefix.appendingPathExtension("size"), encoding: .utf8)
            guard Int64(previousTotal) == expected else { throw StreamFailure("The resumed resource changed its total length.") }
            guard DownloadFiles.size(prefix) == saved else {
                throw StreamFailure("The partial response is missing its saved prefix.")
            }
            // Assemble into a new staging file, leaving the durable prefix untouched on
            // a failed write. Stream in bounded chunks, including for large MP4 files.
            let merged = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: merged) }
            try FileManager.default.copyItem(at: prefix, to: merged)
            let output = try FileHandle(forWritingTo: merged), input = try FileHandle(forReadingFrom: file)
            defer { try? output.close(); try? input.close() }
            try output.seek(toOffset: UInt64(saved))
            while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            try output.close(); try input.close()
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: merged, to: file)
        }
        guard DownloadFiles.size(file) == assembled else { throw StreamFailure("The resumed file has the wrong length.") }
        let complete = assembled == expected
        if !complete {
            // Same-directory atomic replacement retains partial bytes over pause/relaunch.
            let staging = prefix.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: staging) }
            try FileManager.default.copyItem(at: file, to: staging)
            try Data(String(expected).utf8).write(to: prefix.appendingPathExtension("size"), options: .atomic)
            guard rename(staging.path, prefix.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        return .init(complete: complete, bytes: assembled, expected: expected, resumedFrom: offset > 0 ? offset : nil)
    }
}
