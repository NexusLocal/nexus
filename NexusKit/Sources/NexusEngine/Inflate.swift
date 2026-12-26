import Foundation
import zlib

// Decompresses data that is in memory: one part of a .daf archive, or the start of a gzip file.
enum Inflate {
    enum Format: Int32 {
        case raw = -15
        case gzip = 31
    }

    // The bytes that fit in size. A gzip file that is cut gives the bytes before the cut, and data that is
    // not compressed gives nil.
    static func bytes(of data: Data, format: Format, size: Int) -> Data? {
        var stream = z_stream()

        guard inflateInit2_(&stream, format.rawValue, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return nil
        }

        defer { inflateEnd(&stream) }
        var output = Data(count: size)

        let status = output.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = output.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(output.count)
                return inflate(&stream, Z_SYNC_FLUSH)
            }
        }

        guard [Z_OK, Z_STREAM_END, Z_BUF_ERROR].contains(status) else {
            return nil
        }

        return output.prefix(Int(stream.total_out))
    }
}
