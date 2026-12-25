import CryptoKit
import Security
import XCTest
@testable import VaultPass

final class KeyFileConverterTests: XCTestCase {
    private let converter = KeyFileConverter()

    private func pem(_ label: String, _ der: Data) -> Data {
        Data("-----BEGIN \(label)-----\n\(der.base64EncodedString(options: .lineLength64Characters))\n-----END \(label)-----\n".utf8)
    }

    private func assertThrows(_ expected: KeyFileError, _ data: Data, password: String? = nil, line: UInt = #line) {
        XCTAssertThrowsError(try converter.read(data, password: password), line: line) {
            XCTAssertEqual($0 as? KeyFileError, expected, line: line)
        }
    }

    func testECKeyReadsFromEveryContainerAndExportsAsP8() throws {
        let key = P256.Signing.PrivateKey()
        for data in [key.derRepresentation, Data(key.pemRepresentation.utf8)] {
            let contents = try converter.read(data, password: nil)
            XCTAssertTrue(try XCTUnwrap(contents.privateKey).publicKey.hasPrefix("ecdsa-sha2-nistp256 "))
            let p8 = try converter.write(contents, as: .p8)
            XCTAssertEqual(try P256.Signing.PrivateKey(pemRepresentation: String(decoding: p8, as: UTF8.self)).rawRepresentation,
                           key.rawRepresentation)
            let openSSH = try converter.write(contents, as: .openSSH)
            XCTAssertEqual(try converter.read(openSSH, password: nil).privateKey?.pkcs8, key.derRepresentation)
        }
    }

    func testRSAKeyConvertsToOpenSSHAndPKCS8() throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        let key = try XCTUnwrap(SecKeyCreateRandomKey(attributes, nil))
        let pkcs1 = try XCTUnwrap(SecKeyCopyExternalRepresentation(key, nil) as Data?)
        let contents = try converter.read(pem("RSA PRIVATE KEY", pkcs1), password: nil)
        let pkcs8 = try converter.write(contents, as: .pem)
        let again = try converter.read(pkcs8, password: nil)
        XCTAssertEqual(again.privateKey?.publicKey, contents.privateKey?.publicKey)
        XCTAssertEqual(again.privateKey?.pkcs8, contents.privateKey?.pkcs8)

        // An RSA key read back from OpenSSH keeps its public key but cannot become PKCS#8.
        let fromOpenSSH = try converter.read(converter.write(contents, as: .openSSH), password: nil)
        XCTAssertEqual(fromOpenSSH.privateKey?.publicKey, contents.privateKey?.publicKey)
        XCTAssertThrowsError(try converter.write(fromOpenSSH, as: .p8)) {
            XCTAssertEqual($0 as? KeyFileError, .rsaNeedsOriginal)
        }

        var damaged = pkcs1
        damaged[damaged.count / 2] ^= 1
        assertThrows(.damaged, pem("RSA PRIVATE KEY", damaged))
    }

    func testP12NeedsItsPasswordAndExportsCertificateAndKey() throws {
        assertThrows(.passwordRequired, Self.p12)
        assertThrows(.wrongPassword, Self.p12, password: "wrong")
        let contents = try converter.read(Self.p12, password: "test")
        XCTAssertEqual(contents.certificates.count, 1)
        XCTAssertNotNil(contents.privateKey?.pkcs8)
        let der = try converter.write(contents, as: .certificateDER)
        let crt = try converter.write(contents, as: .certificateCRT)
        for data in [der, crt] {
            XCTAssertEqual(try converter.read(data, password: nil), KeyFileContents(certificates: contents.certificates))
        }
        let bundle = Data("Bag Attributes\n".utf8) + crt + (try converter.write(contents, as: .p8))
        let read = try converter.read(bundle, password: nil)
        XCTAssertEqual(read.certificates, contents.certificates)
        XCTAssertEqual(read.privateKey?.publicKey, contents.privateKey?.publicKey)
    }

    func testRefusesEncryptedOversizedAndUnknownFiles() throws {
        assertThrows(.encryptedKey, pem("ENCRYPTED PRIVATE KEY", Data([0x30, 0])))
        assertThrows(.encryptedKey, Data("-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\n\nAAAA\n-----END RSA PRIVATE KEY-----\n".utf8))
        assertThrows(.tooLarge, Data(count: CertificateFile.limit + 1))
        for data in [Data(), Data("text".utf8), Data([0x30, 0x84, 0xff, 0xff, 0xff, 0xff])] { assertThrows(.unsupported, data) }
        assertThrows(.damaged, Data("-----BEGIN PRIVATE KEY-----\nAAAA".utf8))
        XCTAssertThrowsError(try converter.write(KeyFileContents(), as: .certificateCRT))
    }

    func testExportedFileIsReadableOnlyByItsOwner() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) } // Best-effort cleanup of a temporary file.
        try KeyFileDocument.wrapper(Data("key".utf8)).write(to: url, options: .atomic, originalContentsURL: nil)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try Data(contentsOf: url), Data("key".utf8))
    }

    func testWindowsLineEndingsAreNormalized() throws {
        let text = String(decoding: try converter.write(converter.read(P256.Signing.PrivateKey().derRepresentation, password: nil),
                                                        as: .openSSH), as: UTF8.self)
        let read = try converter.read(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8), password: nil)
        XCTAssertEqual(read.privateKey?.openSSH, text)
    }

    func testOpenSSHKeyWithDamagedPaddingIsRefused() throws {
        let text = String(decoding: try converter.write(converter.read(P256.Signing.PrivateKey().derRepresentation, password: nil),
                                                        as: .openSSH), as: UTF8.self)
        var bytes = try XCTUnwrap(Data(base64Encoded: text.split(separator: "\n").dropFirst().dropLast().joined()))
        // Appending a byte to the private section breaks the 1, 2, 3… padding sequence.
        let magicAndHeader = 15 + 8 + 8 + 4 + 4
        let publicLength = bytes[magicAndHeader..<magicAndHeader + 4].reduce(0) { $0 << 8 | Int($1) }
        let lengthAt = magicAndHeader + 4 + publicLength
        let length = bytes[lengthAt..<lengthAt + 4].reduce(0) { $0 << 8 | Int($1) } + 1
        bytes.replaceSubrange(lengthAt..<lengthAt + 4, with: withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0) })
        bytes.append(0xEE)
        assertThrows(.damaged, pem("OPENSSH PRIVATE KEY", bytes))

        // A valid but cut-short sequence leaves a partial block.
        var short = try XCTUnwrap(Data(base64Encoded: text.split(separator: "\n").dropFirst().dropLast().joined()))
        if short.last == UInt8(1) || short.last.map({ $0 < 8 }) == true {
            short.removeLast()
            short.replaceSubrange(lengthAt..<lengthAt + 4, with: withUnsafeBytes(of: UInt32(length - 2).bigEndian) { Data($0) })
            assertThrows(.damaged, pem("OPENSSH PRIVATE KEY", short))
        }
    }

    func testCertificatesStayExportableBesideAProtectedKey() throws {
        let certificate = try converter.read(Self.p12, password: "test").certificates[0]
        let bundle = pem("CERTIFICATE", certificate) + pem("ENCRYPTED PRIVATE KEY", Data([0x30, 0]))
        let contents = try converter.read(bundle, password: nil)
        XCTAssertEqual(try converter.write(contents, as: .certificateDER), certificate)
        XCTAssertThrowsError(try converter.write(contents, as: .p8)) {
            XCTAssertEqual($0 as? KeyFileError, .encryptedKey)
        }
    }

    func testHeaderAndFooterSharingDashesIsRefused() {
        assertThrows(.damaged, Data("-----BEGIN PRIVATE KEY-----END PRIVATE KEY-----".utf8))
    }

    func testOpenSSHKeyWithAnotherPublicKeyIsRefused() throws {
        let text = String(decoding: try converter.write(
            converter.read(P256.Signing.PrivateKey().derRepresentation, password: nil), as: .openSSH), as: UTF8.self)
        var bytes = try XCTUnwrap(Data(base64Encoded: text.split(separator: "\n").dropFirst().dropLast().joined()))
        // The first copy of the point is in the public section, which ssh reads on its own.
        let curve = try XCTUnwrap(bytes.range(of: Data("nistp256".utf8), in: 60..<bytes.count))
        bytes[curve.upperBound + 10] ^= 1
        assertThrows(.damaged, pem("OPENSSH PRIVATE KEY", bytes))
    }

    /// Made for this test with OpenSSL (P-256, "CN=VaultPass Test", password "test"); used nowhere else.
    private static let p12 = Data(base64Encoded: """
        MIIEFAIBAzCCA8IGCSqGSIb3DQEHAaCCA7MEggOvMIIDqzCCAloGCSqGSIb3DQEHBqCCAkswggJHAgEAMIICQAYJKoZIhvcNAQcBMF8GCSqGSI
        b3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBBnu1wIAws8QB5JokAUaJrqAgIIADAMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQUWE5gtYwJd5a
        Nc33hAcpuICCAdAvcVurJIdE3gZ4JKX0GVH6awf0OlrRQq280FO6mgwMvCy+8b44ODGgWKZ6gTcygJ2G+pGSkXCFzw8BRvu5XUnnjrQyF2+OO1
        XUT4la69RwYy3qc2Q1wfBVBaTV5VhvMnUeInKGPk7gyaphBqq2zOQ8XamAG8QdbZ5tSVu2KLRwn6s5DxtW0fzKJffsHggkdQD3gQT3cIcIH+V+
        Py1CoOqoG/n9osEtg+DAdT+rL0HDk13doartWwjRSSSvyZtLiTSKoYk9rU9+ZNblZM3OJQDJTgYMa/mHD8cnRbTykuTnQOEKWxjaMTHb332o4R
        ad3GI5JSLPqBA+ETI3dOXr/OMU3TztBY5IUuACDlYJe1nsiJUj4WoF1Hj+CX4DWELvnNi2rnc1dlgeUoPe4wTFmI3kae7UZkWxgRPHIa9nm5yX
        7bhDWSfXF/kviSJnsyAhejihaQtKpxpKqui9b/8y/N8aBZOeGdHu/QPwl+wdaQhxUhmZ6uXCcjrJwifLzVBSgAJd+UdnNRsDgFS2rIhlVsvBzG
        BTxCoD/nJlqUgDvLXhdjcexSxbUs9DcEJFSnY6rkEazic/CKTJDleBkKR/HXNVK3e8giI6EVNp+7vV1gcP5TCCAUkGCSqGSIb3DQEHAaCCAToE
        ggE2MIIBMjCCAS4GCyqGSIb3DQEMCgECoIH3MIH0MF8GCSqGSIb3DQEFDTBSMDEGCSqGSIb3DQEFDDAkBBAjTXqTjMr7KBRoPYIXsOW9AgIIAD
        AMBggqhkiG9w0CCQUAMB0GCWCGSAFlAwQBKgQQ4wbUd4qTOryvxig8sgC6MgSBkKfIJhyJ8tCxdSxOSCLUaxRZJt+bklzTe+jPVfQ/TIjlShG7
        +uR6Dua58fdkhnUIukNZKvjT50rvUDy7W41H45XVlNrOxUiz5SSuTzvmTGp3OC4Yv3hWjZaRJjQANQDV1p3Z5TN4gRY0zApA0BJwssCrczkN36
        V2z3wHX8UdE5TNsfENdF+4hiFRg78d2xCq0TElMCMGCSqGSIb3DQEJFTEWBBQlqXH31Oyp8bqJ6GyC4VUxoGPcEjBJMDEwDQYJYIZIAWUDBAIB
        BQAEINAJBV3POtwGVwkQrNSY48AlGCRmCirNsbIGH5fgO857BBA5dF0+kSEqv30yE8IzY6qpAgIIAA==
        """, options: .ignoreUnknownCharacters)!
}
