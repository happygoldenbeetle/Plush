import Foundation

@main struct TransferChecks {
    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw StreamFailure("CHECK FAILED: " + message) }
    }
    static func reject(_ message: String, _ work: () throws -> Void) throws {
        do { try work() } catch { return }
        throw StreamFailure("CHECK FAILED: " + message)
    }
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("incoming")
        let resource = DownloadPlan.Resource(name: "file1.ts", url: URL(string: "https://example.com/segment.ts")!, headers: [:], kind: .segment)
        let whole = Data(0..<10)
        func receive(_ bytes: Data, _ header: String?, request: String? = nil, offset: Int64? = nil,
                     status: Int = 206, item: DownloadPlan.Resource = resource) throws -> DownloadTransfer.Result {
            try bytes.write(to: file)
            return try DownloadTransfer.receive(file, resource: item, directory: directory, status: status,
                                                contentRange: header, requestedRange: request, resumedOffset: offset)
        }
        let first = try receive(whole.prefix(4), "bytes 0-3/10")
        try require(!first.complete && first.bytes == 4, "partial response is retained, not marked finished")
        try require(try DownloadTransfer.savedLength(resource, directory: directory) == 4, "partial bytes and total survive disk reload")
        try require(DownloadTransfer.requestRange(resource, saved: 4) == "bytes=4-", "continue at saved offset")
        for (header, bytes) in [("bytes 5-9/10", Data(whole.suffix(5))), ("bytes 4-9/10", Data(whole.suffix(5))),
                                ("bytes 4-7/8", Data(whole[4..<8])), ("bytes 4-9/11", Data(whole[4..<10]))] {
            try reject("reject mismatch without overwriting prefix") { _ = try receive(bytes, header, request: "bytes=4-") }
            let prefix = try DownloadTransfer.partial(resource, directory: directory)
            try require(try Data(contentsOf: prefix) == whole.prefix(4), "invalid response retains original prefix")
        }
        let second = try receive(Data(whole[4..<7]), "bytes 4-6/10", request: "bytes=4-")
        try require(!second.complete && second.bytes == 7 && second.resumedFrom == 4, "append a middle range once")
        let last = try receive(whole.suffix(3), "bytes 7-9/10", request: "bytes=7-")
        try require(last.complete && last.bytes == 10 && last.resumedFrom == 7, "append final range at requested offset")
        try require(try Data(contentsOf: file) == whole, "reconstructed bytes equal original, without gaps or duplication")
        try DownloadTransfer.removePartial(resource, directory: directory)

        let daemon = try receive(whole, "bytes 4-9/10", offset: 4)
        try require(daemon.complete && daemon.bytes == 10 && daemon.resumedFrom == 4, "accept daemon-assembled ordinary segment")
        try require(try Data(contentsOf: file) == whole, "do not append a daemon prefix twice")
        let restoredDaemon = try receive(whole, "bytes 4-9/10", request: "bytes=4-", offset: 4)
        try require(restoredDaemon.complete && restoredDaemon.bytes == 10, "restored daemon request can expose its resume Range")
        try reject("reject raw tail without saved prefix") { _ = try receive(whole.suffix(6), "bytes 4-9/10", request: "bytes=4-") }
        try reject("reject daemon resume offset mismatch") { _ = try receive(whole, "bytes 4-9/10", offset: 5) }

        _ = try receive(whole.prefix(4), "bytes 0-3/10")
        let nestedResume = try receive(whole.suffix(6), "bytes 6-9/10", request: "bytes=4-", offset: 2)
        try require(nestedResume.complete && (try Data(contentsOf: file)) == whole, "combine app prefix with daemon-assembled tail exactly once")
        try DownloadTransfer.removePartial(resource, directory: directory)
        _ = try receive(whole.prefix(4), "bytes 0-3/10")
        let restart = try receive(Data(repeating: 99, count: 10), nil, request: "bytes=4-", status: 200)
        try require(restart.complete && restart.resumedFrom == nil, "200 restarts at zero")
        try require(try Data(contentsOf: file) == Data(repeating: 99, count: 10), "200 body replaces instead of appending")
        try DownloadTransfer.removePartial(resource, directory: directory)

        var ranged = resource; ranged.byteRange = .init(offset: 100, length: 10)
        let rangedDaemon = try receive(whole, "bytes 104-109/1000", request: "bytes=100-109", offset: 4, item: ranged)
        try require(rangedDaemon.complete && rangedDaemon.bytes == 10, "daemon resume within a playlist byte range")
        _ = try receive(whole.prefix(4), "bytes 100-103/1000", request: "bytes=100-109", item: ranged)
        try require(DownloadTransfer.requestRange(ranged, saved: 4) == "bytes=104-109", "preserve remote backing-file base")
        let rangedAppend = try receive(whole.suffix(6), "bytes 104-109/1000", request: "bytes=104-109", item: ranged)
        try require(rangedAppend.complete && (try Data(contentsOf: file)) == whole, "append bounded media range at local offset")
        try DownloadTransfer.removePartial(ranged, directory: directory)
        for header in [nil, "bytes 10-9/20", "bytes 0-10/10", "bytes 0-9/*", "bytes 0-999999999999999999999/1000", "garbage"] {
            try reject("reject malformed or unbounded Content-Range") { _ = try receive(whole, header) }
        }
        try reject("reject range beyond the declared media window") {
            _ = try receive(whole, "bytes 100-110/1000", request: "bytes=100-109", item: ranged)
        }
        print("PASS: 206 append, exact offsets/totals, durable prefixes, daemon assembly, nested resume, 200 restart, and malformed ranges")
    }
}
