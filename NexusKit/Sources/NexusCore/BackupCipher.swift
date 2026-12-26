import CommonCrypto
import CryptoKit
import Foundation

// All-in-One WP Migration and Duplicator encrypt each part of a file with AES-256-CBC and PKCS#7
// padding. A part starts with its IV of 16 bytes.
public enum BackupCipher {
    public static let blockLength = kCCBlockSizeAES128

    public static func decrypt(_ part: Data, key: Data) -> Data? {
        guard part.count >= 2 * blockLength, part.count % blockLength == 0, key.count == kCCKeySizeAES256 else {
            return nil
        }

        return decrypt(part.dropFirst(blockLength), key: key, iv: part.prefix(blockLength), options: kCCOptionPKCS7Padding)
    }

    static func decrypt(_ data: Data, key: Data, iv: Data, options: Int) -> Data? {
        var plain = Data(count: data.count)
        var length = 0

        let status = plain.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(options), keyBytes.baseAddress, keyBytes.count, ivBytes.baseAddress, input.baseAddress, input.count, output.baseAddress, output.count, &length)
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            return nil
        }

        return plain.prefix(length)
    }

    // Version 5.0.0 of the archive uses the password itself. Later versions use the start of the
    // SHA-256 of the password, as text in lower case.
    public static func dupArchiveKey(password: String, version: String) -> Data {
        guard VersionLine.isOlder(version, than: "5.0.1") else {
            let text = SHA256.hash(data: Data(password.utf8)).map { String(format: "%02x", $0) }.joined()
            return Data(text.utf8.prefix(kCCKeySizeAES256))
        }

        let bytes = Data(password.utf8.prefix(kCCKeySizeAES256))
        return bytes + Data(count: kCCKeySizeAES256 - bytes.count)
    }
}

// The database file of UpdraftPlus that ends in .crypt. It is one run of AES-CBC without a salt and with
// an empty IV. The key is the password, filled with NUL bytes to 16, 20, 24, 28 or 32 bytes.
public struct UpdraftCipher: Sendable {
    private let key: Data
    private let rijndael: Rijndael?
    // Each part continues where the part before it ended.
    private var lastBlock = Data(count: BackupCipher.blockLength)

    public init(password: String) {
        let bytes = Data(password.utf8.prefix(kCCKeySizeAES256))
        let length = max(kCCKeySizeAES128, (bytes.count + 3) / 4 * 4)
        key = bytes + Data(count: length - bytes.count)
        rijndael = [kCCKeySizeAES128, kCCKeySizeAES192, kCCKeySizeAES256].contains(length) ? nil : Rijndael(key: key)
    }

    // The next part of the file. nil when its length is not a multiple of the block length.
    public mutating func decrypt(_ part: Data) -> Data? {
        guard !part.isEmpty, part.count % BackupCipher.blockLength == 0 else {
            return nil
        }

        let iv = lastBlock
        lastBlock = Data(part.suffix(BackupCipher.blockLength))
        return rijndael?.decrypt(part, iv: iv) ?? BackupCipher.decrypt(part, key: key, iv: iv, options: 0)
    }

    // The file has no check of its password. The original is a gzip file, and each gzip file starts with
    // these bytes.
    public static func isGzip(_ start: Data) -> Bool {
        start.starts(with: [0x1F, 0x8B, 0x08])
    }

    // UpdraftPlus fills the last block only when it is not full, with bytes that hold their own count.
    // The end of a file without padding can look the same, so the caller checks the result.
    public static func paddingLength(of end: Data) -> Int {
        guard let count = end.last.map(Int.init), (1..<BackupCipher.blockLength).contains(count), end.suffix(count).allSatisfy({ Int($0) == count }) else {
            return 0
        }

        return count
    }
}

// AES is Rijndael with a key of 16, 24 or 32 bytes. phpseclib of UpdraftPlus also uses a key of 20 or 28
// bytes, and CommonCrypto does not know those.
struct Rijndael: Sendable {
    private let roundKeys: [UInt32]
    private let inverseRoundKeys: [UInt32]
    private let rounds: Int

    init(key: Data) {
        let words = key.count / 4
        rounds = words + 6
        var keys = stride(from: 0, to: key.count, by: 4).map { Self.word([UInt8](key), at: $0) }
        var constant: UInt8 = 1

        for index in words..<4 * (rounds + 1) {
            var value = keys[index - 1]

            if index % words == 0 {
                value = Self.substituted(value << 8 | value >> 24) ^ UInt32(constant) << 24
                constant = Self.doubled(constant)
            } else if words > 6, index % words == 4 {
                value = Self.substituted(value)
            }

            keys.append(keys[index - words] ^ value)
        }

        roundKeys = keys
        inverseRoundKeys = keys.map { key in
            (0..<4).reduce(UInt32(0)) { $0 ^ Self.rotated(Self.table[Int(Self.box[Int(Self.byte(key, $1))])], $1) }
        }
    }

    // A database can be large, so the state is four values and not an array.
    func decrypt(_ data: Data, iv: Data) -> Data {
        typealias State = (UInt32, UInt32, UInt32, UInt32)
        let table = Self.table
        let inverseBox = Self.inverseBox
        var output = Data(count: data.count)

        func state(_ bytes: UnsafeRawBufferPointer, at start: Int) -> State {
            func word(_ index: Int) -> UInt32 {
                UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: start + 4 * index, as: UInt32.self))
            }

            return (word(0), word(1), word(2), word(3))
        }

        func mixed(_ first: UInt32, _ second: UInt32, _ third: UInt32, _ fourth: UInt32) -> UInt32 {
            table[Int(Self.byte(first, 0))]
                ^ Self.rotated(table[Int(Self.byte(second, 1))], 1)
                ^ Self.rotated(table[Int(Self.byte(third, 2))], 2)
                ^ Self.rotated(table[Int(Self.byte(fourth, 3))], 3)
        }

        func last(_ first: UInt32, _ second: UInt32, _ third: UInt32, _ fourth: UInt32) -> UInt32 {
            UInt32(inverseBox[Int(Self.byte(first, 0))]) << 24
                | UInt32(inverseBox[Int(Self.byte(second, 1))]) << 16
                | UInt32(inverseBox[Int(Self.byte(third, 2))]) << 8
                | UInt32(inverseBox[Int(Self.byte(fourth, 3))])
        }

        output.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                var previous = iv.withUnsafeBytes { state($0, at: 0) }

                for start in stride(from: 0, to: input.count, by: BackupCipher.blockLength) {
                    let block = state(input, at: start)
                    let end = 4 * rounds
                    var s: State = (block.0 ^ roundKeys[end], block.1 ^ roundKeys[end + 1], block.2 ^ roundKeys[end + 2], block.3 ^ roundKeys[end + 3])

                    for key in stride(from: end - 4, to: 0, by: -4) {
                        s = (
                            mixed(s.0, s.3, s.2, s.1) ^ inverseRoundKeys[key],
                            mixed(s.1, s.0, s.3, s.2) ^ inverseRoundKeys[key + 1],
                            mixed(s.2, s.1, s.0, s.3) ^ inverseRoundKeys[key + 2],
                            mixed(s.3, s.2, s.1, s.0) ^ inverseRoundKeys[key + 3]
                        )
                    }

                    let plain = (
                        last(s.0, s.3, s.2, s.1) ^ roundKeys[0] ^ previous.0,
                        last(s.1, s.0, s.3, s.2) ^ roundKeys[1] ^ previous.1,
                        last(s.2, s.1, s.0, s.3) ^ roundKeys[2] ^ previous.2,
                        last(s.3, s.2, s.1, s.0) ^ roundKeys[3] ^ previous.3
                    )
                    output.storeBytes(of: plain.0.bigEndian, toByteOffset: start, as: UInt32.self)
                    output.storeBytes(of: plain.1.bigEndian, toByteOffset: start + 4, as: UInt32.self)
                    output.storeBytes(of: plain.2.bigEndian, toByteOffset: start + 8, as: UInt32.self)
                    output.storeBytes(of: plain.3.bigEndian, toByteOffset: start + 12, as: UInt32.self)
                    previous = block
                }
            }
        }

        return output
    }

    private static func word(_ bytes: [UInt8], at start: Int) -> UInt32 {
        bytes[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func byte(_ word: UInt32, _ index: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: word >> (24 - 8 * index))
    }

    private static func rotated(_ word: UInt32, _ count: Int) -> UInt32 {
        count == 0 ? word : word >> (8 * count) | word << (32 - 8 * count)
    }

    private static func substituted(_ word: UInt32) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(box[Int(byte(word, $1))]) }
    }

    private static func doubled(_ value: UInt8) -> UInt8 {
        value << 1 ^ (value & 0x80 == 0 ? 0 : 0x1B)
    }

    private static func product(_ value: UInt8, _ factor: UInt8) -> UInt8 {
        var result: UInt8 = 0
        var value = value
        var factor = factor

        while factor > 0 {
            if factor & 1 == 1 {
                result ^= value
            }

            value = doubled(value)
            factor >>= 1
        }

        return result
    }

    private static let box: [UInt8] = {
        var box = [UInt8](repeating: 0x63, count: 256)

        for value in UInt8(1)...255 {
            let inverse = (UInt8(1)...255).first { product(value, $0) == 1 } ?? 0
            let mixed = (1...4).reduce(inverse) { $0 ^ (inverse << $1 | inverse >> (8 - $1)) }
            box[Int(value)] = mixed ^ 0x63
        }

        return box
    }()

    private static let inverseBox: [UInt8] = {
        var inverse = [UInt8](repeating: 0, count: 256)

        for (index, value) in box.enumerated() {
            inverse[Int(value)] = UInt8(index)
        }

        return inverse
    }()

    // The inverse substitution and the inverse column step of one byte, in one table.
    private static let table: [UInt32] = inverseBox.map { value in
        [0x0E, 0x09, 0x0D, 0x0B].reduce(0) { $0 << 8 | UInt32(product(value, $1)) }
    }
}
