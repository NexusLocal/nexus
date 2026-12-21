import Darwin

// A walk of a folder with readdir (issue #25). Each entry of a folder gives the type of its item.
// So the walk reads no item by itself. The walk of FileManager made a URL and read the type of
// each item. For a vendor/ of 87,000 files that took 0.7 s of each clone of a new workspace. The
// walk does not follow a link to a folder. A folder that the walk cannot open stays out.
public enum FolderWalk {
    public enum Kind: Equatable, Sendable {
        case folder
        case link
        case other
    }

    // path is the place of the item in folder, without a / at the start. depth is 1 for an item of
    // folder itself. A walk with maxDepth visits the items of that depth, but not their content.
    // Only the items of kinds get a visit. A vendor/ holds mostly files, and the path of each file
    // was half of the time of the walk.
    public static func walk(_ folder: String, maxDepth: Int = .max, kinds: Set<Kind> = [.folder, .link, .other], visit: (_ path: String, _ kind: Kind, _ depth: Int) -> Void) {
        var pending: [(path: String, depth: Int)] = [("", 1)]
        let visitsFiles = kinds.contains(.other)

        while let next = pending.popLast() {
            let full = next.path.isEmpty ? folder : "\(folder)/\(next.path)"

            guard let handle = opendir(full) else {
                continue
            }

            defer { closedir(handle) }

            while let entry = readdir(handle) {
                let type = Int32(entry.pointee.d_type)

                if !visitsFiles, type != DT_DIR, type != DT_LNK, type != DT_UNKNOWN {
                    continue
                }

                let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                }

                guard name != ".", name != ".." else {
                    continue
                }

                let path = next.path.isEmpty ? name : "\(next.path)/\(name)"
                let kind = kind(of: type, at: "\(folder)/\(path)")

                if kinds.contains(kind) {
                    visit(path, kind, next.depth)
                }

                if kind == .folder, next.depth < maxDepth {
                    pending.append((path, next.depth + 1))
                }
            }
        }
    }

    // A disk that gives no type in its folder entries gives DT_UNKNOWN. Then the item is read.
    private static func kind(of type: Int32, at path: String) -> Kind {
        switch type {
        case DT_DIR:
            return .folder
        case DT_LNK:
            return .link
        case DT_UNKNOWN:
            var info = stat()

            guard lstat(path, &info) == 0 else {
                return .other
            }

            switch info.st_mode & S_IFMT {
            case S_IFDIR: return .folder
            case S_IFLNK: return .link
            default: return .other
            }
        default:
            return .other
        }
    }
}
