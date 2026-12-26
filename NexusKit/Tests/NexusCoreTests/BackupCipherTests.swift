import CommonCrypto
import Foundation
import Testing
@testable import NexusCore

struct BackupCipherTests {
    // UpdraftPlus 1.26.17 encrypted the same gzip file of 194 bytes with each password. The passwords give
    // a key of 16, 20, 24, 28 and 32 bytes.
    static let encrypted = [
        "kort": "P5RQvhdNN2EGV4/DuSehNRIAcrpxcZ8blV7Pt4ODGgQGIKfyurprxi9+JxHAFZoXCBeMfREcIJfGOqaLml3rTA8qrnlCWOdCjJJbOoBlgytGDWjx1mYLHBNaKZ4BW0ksCCL2deznBbLGWiScNoCEHN/wkd4DDx/fFGEruX+xgBKoBJJxDpkMvtmoW474VzozXcE/imRUvMTjMG34vSlgT4mtOARtoe4y0UDwNLDg7cgAPlb+6XFW86fJJI1NKOeX6K/pFYpsL3xwp/anYRQWBA==",
        "achttien tekens 18": "X2cThJsX6m+5/Mjmmk20zm+/0pJ4dWxuApt+XuwHLBKHHhnzmaQ3SbZ2dbKbEdAlgYebPjMH7JTMTwlDusICI1vlzNJOFk+iLDa/pmyELjnAv0nVRYk284G9FrLINZClfer/znayuRFtJ4ycLvobi+N+zb5AGIz4l7lish8xqSk9K8NA9OLcIMS6tkcb93noAnV2TNlhkM/n9CdNsyPjFUXJTEx7cPbVfpMQD2EZb6eOgu0ydNWtvaIVXK4Uh5zKWMactqfnZArOZP66om7ekw==",
        "tweeentwintig tekens22": "2eOl1HytJ7u9IFpRaV6zzt8BrZ5PDvCY1fI8zEYb2JSmdB39k6TkLys7WYPwT5ZfUJjCTieIz+qmJTDN84ANdX3EM6VfqlNImMQlmmGcEyu8hCKMseTqTd5mWuKaEMRkaq6bDJmX91wEkmLVEbzb7Gg51zfZ0kLiSgVdEtXa5tXSd0T/tJP2BNVFwpJOPc8+Q+s1JJJlMQq9hPgRcLYrJptP1ZxaJjHdPqpkU34liy6JLCz/WIbWyEG3ddO/B9N2j0/GnxMncaitvWdW0iunGg==",
        "zesentwintig tekens hier26": "LdihVSqxOhXX3yu/iHG4kkIemPB/IYmboUhndlD2zF6ocOHlPgtd3oIwuTnxI1R5Va0mkGj2Vag9nlEONHVQm2DeXDmcCUE9yvfk7z1Cs6TPt9pp6mTteHcj2qAsRJOClewoMtIdWq2sNdkEaO/xwscWjcWEvGMsOzmSL114PB1R2KtoMYN4V2Q093DOvhC+Y/1mu1XIxNJdZQAs7fIMZJ0pcnI3NDzA/eBIJJWJzC4uAyNTOtnXYsE/Uv4pDys+ABgg43V0SjXgdzfdxdsDhw==",
        "een wachtwoord van meer dan 32 tekens lang": "4UC7yk1cxsj3U/VhGhcMD8q717y3W5/7NqXzAJEtxngMhtfIEw2VAOSEPSt+CMy6I5btVMkhN46yk+8cfLoXbtvuEWhFi5Kn98JpbZRhOkKcW3yFkSxyzbd7865u4/QD1Pl/CpcoRtm/VzbVsbGlmegL/BCI0HE531Hsd66DLOcNWTwDsh1DzWOY3bE3Nez9wwN3T3s7JdTsqqxbS0lvGalv7BWIeeHgHwvJCLVWY6n6Wyt066Qu0YZ9uyOJQ/BohT7+CGybhbpBl8bUDL5Kgg==",
    ]

    @Test func eachLengthOfAPasswordOpensAFileOfUpdraftPlus() throws {
        var files: Set<Data> = []

        for (password, text) in Self.encrypted {
            let data = try #require(Data(base64Encoded: text))
            var cipher = UpdraftCipher(password: password)
            let answer = cipher.decrypt(data)
            let plain = try #require(answer)

            #expect(UpdraftCipher.isGzip(plain), "\(password)")
            #expect(UpdraftCipher.paddingLength(of: plain) == 14)
            files.insert(plain.dropLast(14))
        }

        #expect(files.count == 1)
        #expect(files.first?.count == 194)
    }

    @Test(arguments: ["kort", "achttien tekens 18"])
    func theFileCanComeInParts(password: String) throws {
        let data = try #require(Self.encrypted[password].flatMap { Data(base64Encoded: $0) })
        var whole = UpdraftCipher(password: password)
        var parts = UpdraftCipher(password: password)

        let first = parts.decrypt(data.prefix(48))
        let rest = parts.decrypt(data.dropFirst(48))
        let expected = whole.decrypt(data)

        #expect(expected != nil)
        #expect((first ?? Data()) + (rest ?? Data()) == expected)
    }

    @Test func aWrongPasswordGivesNoGzipFile() throws {
        for (password, text) in Self.encrypted {
            let data = try #require(Data(base64Encoded: text))

            for wrong in ["", "Kort", "achttien tekens 19", password + "x".prefix(password.utf8.count < 32 ? 1 : 0)] where wrong != password {
                var cipher = UpdraftCipher(password: wrong)
                let plain = cipher.decrypt(data)

                #expect(plain.map(UpdraftCipher.isGzip) == false)
            }
        }
    }

    @Test func aPartOfABlockIsNoFileOfUpdraftPlus() {
        var cipher = UpdraftCipher(password: "kort")
        let answers = [cipher.decrypt(Data(count: 17)), cipher.decrypt(Data())]

        #expect(answers == [nil, nil])
    }

    // CommonCrypto knows three of the five key lengths. So it can check the own code on those.
    @Test(arguments: [16, 24, 32])
    func theOwnCipherGivesTheSameAsCommonCrypto(length: Int) {
        for _ in 0..<20 {
            let key = Data((0..<length).map { _ in UInt8.random(in: .min ... .max) })
            let iv = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            let data = Data((0..<160).map { _ in UInt8.random(in: .min ... .max) })

            #expect(Rijndael(key: key).decrypt(data, iv: iv) == BackupCipher.decrypt(data, key: key, iv: iv, options: 0))
        }
    }

    @Test func onlyTheEndOfAFileCanBePadding() {
        #expect(UpdraftCipher.paddingLength(of: Data([9, 9, 1])) == 1)
        #expect(UpdraftCipher.paddingLength(of: Data([3, 3, 3])) == 3)
        #expect(UpdraftCipher.paddingLength(of: Data([2, 3, 3])) == 0)
        #expect(UpdraftCipher.paddingLength(of: Data([1, 0])) == 0)
        #expect(UpdraftCipher.paddingLength(of: Data(repeating: 16, count: 16)) == 0)
        #expect(UpdraftCipher.paddingLength(of: Data()) == 0)
    }

    @Test func theKeyOfDuplicatorDependsOnTheVersion() {
        #expect(String(decoding: BackupCipher.dupArchiveKey(password: "secret", version: "5.0.1"), as: UTF8.self) == "2bb80d537b1da3e38bd30361aa855686")
        #expect(BackupCipher.dupArchiveKey(password: "secret", version: "5.0.0") == Data("secret".utf8) + Data(count: 26))
        #expect(BackupCipher.dupArchiveKey(password: String(repeating: "a", count: 40), version: "5.0.0").count == 32)
    }
}
