import Foundation

// What nexus pack-dump does with the dump on its standard input. nexusd gives it as JSON.
public struct DumpPackPlan: Codable, Sendable, Equatable {
    // Comes before the dump, for example the character set of the database.
    public var firstLine: String?
    public var compresses = true
    // Removes what belongs to this server, so the file loads on another one (ExportFilter).
    public var isForOtherServers = false
    // The dump is complete only with this text in its last lines.
    public var lastLine: String?

    public init(firstLine: String? = nil, compresses: Bool = true, isForOtherServers: Bool = false, lastLine: String? = nil) {
        self.firstLine = firstLine
        self.compresses = compresses
        self.isForOtherServers = isForOtherServers
        self.lastLine = lastLine
    }
}

// Reads a dump in parts and writes it for a restore point, the trash or an export.
public final class DumpPacker {
    private static let endSize = 4096

    private let plan: DumpPackPlan
    private let gzip: GzipWriter?
    private let filter: ExportFilter?
    private let write: ([UInt8]) throws -> Void
    private var end: [UInt8] = []

    public init(plan: DumpPackPlan, write: @escaping ([UInt8]) throws -> Void) throws {
        self.plan = plan
        self.write = write
        gzip = plan.compresses ? try GzipWriter(write: write) : nil
        filter = plan.isForOtherServers ? ExportFilter() : nil

        if let firstLine = plan.firstLine {
            try send(Array("\(firstLine)\n".utf8))
        }
    }

    public func feed(_ bytes: UnsafeRawBufferPointer) throws {
        if plan.lastLine != nil {
            end = Array((end + bytes.suffix(Self.endSize)).suffix(Self.endSize))
        }

        if let filter {
            try filter.feed(bytes, write: send)
        } else if let gzip {
            try gzip.append(bytes)
        } else {
            try write(Array(bytes))
        }
    }

    public func finish() throws {
        if let lastLine = plan.lastLine, !String(decoding: end, as: UTF8.self).contains(lastLine) {
            throw DumpPackFailure(text: "The dump is not complete: its last line, \"\(lastLine)\", is not there.")
        }

        try filter?.finish(write: send)
        try gzip?.finish()
    }

    private func send(_ bytes: [UInt8]) throws {
        if let gzip {
            try gzip.append(bytes)
        } else {
            try write(bytes)
        }
    }
}
