import Darwin
import Foundation

enum FileTime {
    // The time of the last write into these files. nil when none of them exists.
    static func newest(of paths: [String]) -> Date? {
        paths.compactMap { path in
            var info = stat()

            guard stat(path, &info) == 0 else {
                return nil
            }

            return Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        }.max()
    }
}
