import Foundation

/// Reads VidSrc's rotating decoder as data. No WebAssembly or JavaScript is executed.
/// The current format supplies two masked key tables to a standard ChaCha20 block.
/// Unknown layouts fail closed so a provider change falls through to another source.
enum VidSrcDecoder {
    private struct Reader {
        var bytes: [UInt8]
        var at = 0
        mutating func byte() throws -> UInt8 {
            guard at < bytes.count else { throw StreamFailure() }
            defer { at += 1 }; return bytes[at]
        }
        mutating func uint() throws -> Int {
            var result = 0
            for shift in stride(from: 0, through: 28, by: 7) {
                let value = try byte()
                guard shift < 28 || value < 16 else { throw StreamFailure() }
                result |= Int(value & 127) << shift
                if value < 128 { return result }
            }
            throw StreamFailure()
        }
        mutating func signed() throws -> Int {
            var result: Int64 = 0, shift = 0
            for _ in 0..<5 {
                let value = try byte()
                result |= Int64(value & 127) << shift; shift += 7
                if value < 128 {
                    if value & 64 != 0 { result |= -(1 << shift) }
                    guard let value = Int32(exactly: result) else { throw StreamFailure() }
                    return Int(value)
                }
            }
            throw StreamFailure()
        }
        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, count <= bytes.count - at else { throw StreamFailure() }
            defer { at += count }; return Array(bytes[at..<(at + count)])
        }
        mutating func expect(_ value: UInt8) throws {
            guard try byte() == value else { throw StreamFailure() }
        }
        mutating func constant() throws -> Int { try expect(0x41); return try signed() }
        mutating func loadAddress() throws -> Int {
            let base = try constant(); try expect(0x28)
            guard try uint() <= 2 else { throw StreamFailure() }
            let offset = try uint()
            guard base >= 0, base <= 65536, offset <= 65536 - base else { throw StreamFailure() }
            return base + offset
        }
    }

    static func decode(_ encrypted: String, module: Data) throws -> [String] {
        guard encrypted.utf8.count <= 128 * 1024, let bytes = Data(base64Encoded: encrypted),
              bytes.count > 12 else { throw StreamFailure() }
        let plain = try chacha20(Array(bytes.dropFirst(12)), key: key(module), nonce: Array(bytes.prefix(12)))
        guard let text = String(bytes: plain, encoding: .utf8) else { throw StreamFailure() }
        let urls = text.split(separator: "\n").map(String.init)
        guard !urls.isEmpty, urls.count <= 16 else { throw StreamFailure() }
        return try urls.map { try StreamTools.mediaURL($0).absoluteString }
    }

    static func key(_ module: Data) throws -> [UInt8] {
        guard module.count <= 128 * 1024 else { throw StreamFailure() }
        var reader = Reader(bytes: Array(module))
        guard try reader.take(8) == [0, 97, 115, 109, 1, 0, 0, 0] else { throw StreamFailure() }
        var bodies: [[UInt8]] = [], segments: [(Int, [UInt8])] = []
        while reader.at < reader.bytes.count {
            let section = try reader.byte(), count = try reader.uint()
            var payload = Reader(bytes: try reader.take(count))
            switch section {
            case 2: // This decoder is self contained. Imported code is never supported.
                guard try payload.uint() == 0 else { throw StreamFailure() }
            case 10:
                let count = try payload.uint()
                guard bodies.isEmpty, count <= 64 else { throw StreamFailure() }
                for _ in 0..<count { bodies.append(try payload.take(payload.uint())) }
                guard payload.at == payload.bytes.count else { throw StreamFailure() }
            case 11:
                let count = try payload.uint()
                guard segments.isEmpty, count <= 64 else { throw StreamFailure() }
                for _ in 0..<count {
                    // Only active data segments in the default memory are understood.
                    let mode = try payload.uint()
                    guard mode == 0 || mode == 2 else { throw StreamFailure() }
                    if mode == 2 { guard try payload.uint() == 0 else { throw StreamFailure() } }
                    let offset = try payload.constant(); try payload.expect(0x0b)
                    let data = try payload.take(payload.uint())
                    guard offset >= 0, offset <= 65536, data.count <= 65536 - offset else { throw StreamFailure() }
                    segments.append((offset, data))
                }
                guard payload.at == payload.bytes.count else { throw StreamFailure() }
            default: break
            }
        }
        guard !segments.isEmpty else { throw StreamFailure() }
        var memory = [UInt8](repeating: 0, count: 65536)
        for (offset, bytes) in segments { memory.replaceSubrange(offset..<(offset + bytes.count), with: bytes) }
        for body in bodies {
            guard let addresses = try? keyAddresses(body) else { continue }
            guard addresses.allSatisfy({ left, right in
                [left, right].allSatisfy { address in
                    segments.contains { offset, bytes in address >= offset && address + 4 <= offset + bytes.count }
                }
            }) else { throw StreamFailure() }
            return addresses.flatMap { left, right in (0..<4).map { memory[left + $0] ^ memory[right + $0] } }
        }
        throw StreamFailure("VidSrc's stream decoder has changed.")
    }

    private static func keyAddresses(_ body: [UInt8]) throws -> [(Int, Int)] {
        var reader = Reader(bytes: body)
        let locals = try reader.uint()
        guard locals <= 64 else { throw StreamFailure() }
        for _ in 0..<locals {
            guard try reader.uint() <= 64 else { throw StreamFailure() }
            try reader.expect(0x7f)
        }
        // Recognize the ChaCha20 sigma words and the masked eight word key.
        for (index, word) in [1634760805, 857760878, 2036477234, 1797285236].enumerated() {
            guard try reader.constant() == word else { throw StreamFailure() }
            try reader.expect(0x21)
            guard try reader.uint() == index + 2 else { throw StreamFailure() }
        }
        var result: [(Int, Int)] = []
        for index in 0..<8 {
            let left = try reader.loadAddress(), right = try reader.loadAddress()
            guard left <= 65532, right <= 65532 else { throw StreamFailure() }
            try reader.expect(0x73); try reader.expect(0x21)
            guard try reader.uint() == index + 6 else { throw StreamFailure() }
            result.append((left, right))
        }
        return result
    }

    /// IETF ChaCha20, counter zero, matching the provider's nonce || ciphertext envelope.
    static func chacha20(_ input: [UInt8], key: [UInt8], nonce: [UInt8]) throws -> [UInt8] {
        guard key.count == 32, nonce.count == 12 else { throw StreamFailure() }
        func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << ($1 * 8) }
        }
        func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 { (value << count) | (value >> (32 - count)) }
        func quarter(_ state: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            state[a] &+= state[b]; state[d] = rotate(state[d] ^ state[a], 16)
            state[c] &+= state[d]; state[b] = rotate(state[b] ^ state[c], 12)
            state[a] &+= state[b]; state[d] = rotate(state[d] ^ state[a], 8)
            state[c] &+= state[d]; state[b] = rotate(state[b] ^ state[c], 7)
        }
        var initial: [UInt32] = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574]
        initial += stride(from: 0, to: 32, by: 4).map { word(key, $0) }
        initial += [0] + stride(from: 0, to: 12, by: 4).map { word(nonce, $0) }
        var output = input
        for offset in stride(from: 0, to: input.count, by: 64) {
            var state = initial
            for _ in 0..<10 {
                quarter(&state, 0, 4, 8, 12); quarter(&state, 1, 5, 9, 13)
                quarter(&state, 2, 6, 10, 14); quarter(&state, 3, 7, 11, 15)
                quarter(&state, 0, 5, 10, 15); quarter(&state, 1, 6, 11, 12)
                quarter(&state, 2, 7, 8, 13); quarter(&state, 3, 4, 9, 14)
            }
            let block = state.enumerated().flatMap { index, value -> [UInt8] in
                let sum = value &+ initial[index]
                return (0..<4).map { UInt8(truncatingIfNeeded: sum >> ($0 * 8)) }
            }
            for i in 0..<min(64, input.count - offset) { output[offset + i] ^= block[i] }
            initial[12] &+= 1
        }
        return output
    }
}
