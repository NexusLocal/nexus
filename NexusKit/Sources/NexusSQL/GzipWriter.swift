import Foundation
import Synchronization
import zlib

// Compresses a stream on some cores at the same time. The result is one normal gzip part, as pigz
// makes it: the blocks end with a sync flush and share one checksum. With a gzip part for each
// block, gzdecode of PHP reads only the first block and gives no error.
public final class GzipWriter {
    public static let blockSize = 1 << 20

    private final class Block: Sendable {
        let result = Mutex<[UInt8]?>(nil)
        let done = DispatchSemaphore(value: 0)
    }

    private let level: Int32
    private let mostWaiting: Int
    private let write: ([UInt8]) throws -> Void
    // One serial queue for each core. macOS always gives a serial queue a thread. A concurrent queue
    // gets none while other threads of the program wait on each core of a Mac with few cores.
    private let queues: [DispatchQueue]
    private var nextQueue = 0
    private var waiting: [Block] = []
    private var buffer: [UInt8] = []
    private var checksum = crc32(0, nil, 0)
    private var size: UInt32 = 0

    public init(level: Int32 = 1, threads: Int = 4, write: @escaping ([UInt8]) throws -> Void) throws {
        self.level = level
        self.write = write
        mostWaiting = threads * 4
        queues = (0..<threads).map { DispatchQueue(label: "nl.roodfruit.nexus.gzip.\($0)") }
        buffer.reserveCapacity(Self.blockSize)
        try write([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 4, 3])
    }

    public func append(_ bytes: UnsafeRawBufferPointer) throws {
        var rest = bytes

        while !rest.isEmpty {
            let part = rest.prefix(Self.blockSize - buffer.count)
            buffer.append(contentsOf: part)
            rest = UnsafeRawBufferPointer(rebasing: rest.dropFirst(part.count))

            if buffer.count == Self.blockSize {
                try compressBuffer()
            }
        }
    }

    public func append(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try append($0) }
    }

    public func finish() throws {
        if !buffer.isEmpty {
            try compressBuffer()
        }

        while !waiting.isEmpty {
            try writeFirst()
        }

        var end: [UInt8] = [3, 0]

        for value in [UInt32(truncatingIfNeeded: checksum), size] {
            end += (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }

        try write(end)
    }

    private func compressBuffer() throws {
        checksum = buffer.withUnsafeBufferPointer { crc32(checksum, $0.baseAddress, uInt($0.count)) }
        size = size &+ UInt32(truncatingIfNeeded: buffer.count)

        let block = Block()
        let bytes = buffer
        waiting.append(block)
        buffer.removeAll(keepingCapacity: true)

        queues[nextQueue].async { [level] in
            let compressed = Self.compressed(bytes, level: level)
            block.result.withLock { $0 = compressed }
            block.done.signal()
        }

        nextQueue = (nextQueue + 1) % queues.count

        if waiting.count >= mostWaiting {
            try writeFirst()
        }
    }

    private func writeFirst() throws {
        let block = waiting.removeFirst()
        block.done.wait()

        guard let compressed = block.result.withLock({ $0 }) else {
            throw DumpPackFailure(text: "The dump cannot be compressed.")
        }

        try write(compressed)
    }

    // Deflate without a header. The sync flush ends the block at a whole byte, so the next block can
    // follow it.
    private static func compressed(_ bytes: [UInt8], level: Int32) -> [UInt8]? {
        var stream = z_stream()

        guard deflateInit2_(&stream, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return nil
        }

        defer { deflateEnd(&stream) }

        var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(bytes.count))) + 64)
        let capacity = output.count
        var input = bytes

        let isDone = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.baseAddress
                stream.avail_out = uInt(target.count)

                return deflate(&stream, Z_SYNC_FLUSH) == Z_OK && stream.avail_in == 0 && stream.avail_out > 0
            }
        }

        guard isDone else {
            return nil
        }

        output.removeLast(Int(stream.avail_out))
        assert(output.count <= capacity)
        return output
    }
}

public struct DumpPackFailure: Error, Equatable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}
