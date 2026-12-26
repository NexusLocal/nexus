import CommonCrypto
import Foundation
import NexusCore
import zlib

// Writes a .daf archive as docs/research-more-backups.md describes it (2.5). A real archive holds code
// with the GPL, so it is not in the repository.
enum DupArchiveFixture {
    static let partSize = 1 << 20
    static let time = 1_763_150_000

    struct File {
        let path: String
        let data: Data
        var mode = "0644"
    }

    static func write(_ files: [File], folders: [String] = [], to url: URL, version: String = "5.0.1", password: String? = nil, isCompressed: Bool = true) throws {
        try data(files, folders: folders, version: version, password: password, isCompressed: isCompressed).write(to: url)
    }

    static func data(_ files: [File], folders: [String] = [], version: String = "5.0.1", password: String? = nil, isCompressed: Bool = true) throws -> Data {
        let hasFlags = !VersionLine.isOlder(version, than: "5.0.0")
        let flags = Data([(isCompressed ? 1 : 0) | (password == nil ? 0 : 2), 0])
        var archive = Data("<A><V>\(version)</V>".utf8)

        if hasFlags {
            archive += Data("<X>".utf8) + flags + Data("</X><P>\(password == nil ? "" : "$6$rounds=50000$salt$hash")</P></A>".utf8)
        } else {
            archive += Data("<C>\(isCompressed)</C></A>".utf8)
        }

        for folder in folders {
            archive += Data("<D><MT>\(time)</MT><P>0755</P><RPL>\(folder.utf8.count)</RPL><RP>\(folder)</RP></D>".utf8)
        }

        for file in files {
            archive += Data("<F><FS>\(file.data.count)</FS><MT>\(time)</MT><P>\(file.mode)</P>".utf8)
            archive += hasFlags ? Data("<X>".utf8) + flags + Data("</X>".utf8) : Data()
            archive += Data("<HA>\(checksum(file.data))</HA><RPL>\(file.path.utf8.count)</RPL><RP>\(file.path)</RP></F>".utf8)

            for start in stride(from: 0, to: file.data.count, by: partSize) {
                let part = file.data.subdata(in: start..<min(start + partSize, file.data.count))
                var stored = isCompressed ? try deflated(part) : part

                if let password {
                    stored = try encrypted(stored, key: BackupCipher.dupArchiveKey(password: password, version: version))
                }

                archive += Data("<G><OS>\(part.count)</OS><SS>\(stored.count)</SS><HA>\(checksum(hasFlags ? part : stored))</HA></G>".utf8)
                archive += stored
            }
        }

        return archive
    }

    static func checksum(_ data: Data) -> String {
        String(format: "%08x", WpressFixture.crc(data))
    }

    private static func deflated(_ data: Data) throws -> Data {
        // The stream of zlib is raw deflate with 2 bytes before it and 4 bytes after it.
        Data(try WpressFixture.gzcompress(data).dropFirst(2).dropLast(4))
    }

    static func encrypted(_ data: Data, key: Data, iv: Data = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }), padding: Bool = true) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var length = 0
        let status = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                iv.withUnsafeBytes { vector in
                    key.withUnsafeBytes { keyBytes in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(padding ? kCCOptionPKCS7Padding : 0), keyBytes.baseAddress, keyBytes.count, vector.baseAddress, source.baseAddress, source.count, target.baseAddress, target.count, &length)
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw WpressFixture.Failure(step: "CCCrypt")
        }

        return padding ? iv + output.prefix(length) : output.prefix(length)
    }
}

// A small site in the form of Duplicator 5.3.1.
enum DuplicatorFixture {
    static let folder = "dup-installer/dup_descriptors_6e4d1b7-26134041"

    static func files(description changes: [String: Any] = [:]) throws -> [DupArchiveFixture.File] {
        let description: [String: Any] = [
            "version_wp": "7.2",
            "wp_tableprefix": "shop_",
            "exportOnlyDB": false,
            "dbInfo": ["dumpFiles": ["schema.sql", "shop_options-h1.sql"]],
            "wpInfo": ["configs": ["realValues": ["homeUrl": "https://shop.example"], "defines": ["DB_CHARSET": ["value": "utf8"]]]],
        ]
        let json = try JSONSerialization.data(withJSONObject: description.merging(changes) { _, new in new }, options: .sortedKeys)

        return [
            .init(path: "__dup__archive__index.json", data: Data(count: 2000)),
            .init(path: ".git/HEAD", data: Data("ref: refs/heads/main\n".utf8)),
            .init(path: "wp-load.php", data: Data("<?php // load\n".utf8)),
            .init(path: "wp-content/index.php", data: Data("<?php // content\n".utf8)),
            .init(path: "20261226_shop_6e4d1b7_20261226134041_installer-backup.php", data: Data("<?php // installer\n".utf8)),
            .init(path: "\(folder)/archive.txt", data: json),
            .init(path: "\(folder)/orig_files/.htaccess", data: Data("Deny from all\n".utf8)),
            .init(path: "\(folder)/orig_files/source_site_htaccess", data: Data("# the rules of the site\n".utf8)),
            .init(path: "\(folder)/orig_files/source_site_wpconfig", data: Data("<?php $table_prefix = 'shop_';\n".utf8)),
            .init(path: "\(folder)/db_dumps/schema.sql", data: Data("CREATE TABLE `shop_options` (a int);\n".utf8)),
            .init(path: "\(folder)/db_dumps/shop_options-h1.sql", data: Data("INSERT IGNORE INTO `shop_options` VALUES (1);\n".utf8)),
        ]
    }
}
