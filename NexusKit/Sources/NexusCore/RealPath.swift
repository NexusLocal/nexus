import Foundation

// The path of a folder without symbolic links and without the / at the end. /tmp is /private/tmp,
// for example. FSEvents and getcwd name folders this way.
public enum RealPath {
    public static func of(_ folder: URL) -> String {
        let path = folder.path(percentEncoded: false)
        return trimmed(resolved(path) ?? path)
    }

    // A file that is gone still has a folder. So it keeps the path that it had.
    public static func ofFile(_ path: String) -> String {
        if let resolved = resolved(path) {
            return resolved
        }

        let file = URL(filePath: path, directoryHint: .notDirectory)
        let folder = of(file.deletingLastPathComponent())
        return folder == "/" ? "/\(file.lastPathComponent)" : "\(folder)/\(file.lastPathComponent)"
    }

    private static func resolved(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else {
            return nil
        }

        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // True when path is folder or a path in it. Both paths come from of(_:).
    public static func contains(_ folder: String, _ path: String) -> Bool {
        folder == "/" || path == folder || path.hasPrefix(folder + "/")
    }
}
