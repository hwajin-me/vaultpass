import CryptoKit
import Foundation
import Security

/// Reads OpenSSH, PEM, PKCS#8, PKCS#1, SEC1, X.509 and PKCS#12 files and writes the unencrypted
/// ones.
///
/// - Security goal: a PEM, DER or P12 key is accepted only after Apple's frameworks have loaded
///   it and, for RSA, signed and verified with it. An RSA key in OpenSSH form cannot be loaded
///   that way (see `OpenSSHKeyCodec.inspect`), so only its framing and public modulus are
///   checked. P12 files are opened in memory only; nothing is added to the system keychain.
/// - Specs: RFC 7468 (PEM), RFC 5208 / 5958 (PKCS#8), RFC 8017 §A.1 (PKCS#1), RFC 5915 (EC),
///   RFC 7292 (PKCS#12), OpenSSH `PROTOCOL.key` through `OpenSSHKeyCodec`.
/// - Intentionally NOT done: certificate trust or expiry checks (this is storage, not TLS);
///   passphrase-protected PEM, PKCS#8 and OpenSSH keys (Apple has no iOS API for them); creating
///   P12 files (`SecItemExport` is macOS only and refuses keys that are not in a keychain).
nonisolated struct KeyFileConverter: KeyFileConverting {

    func read(_ data: Data, password: String?) throws -> KeyFileContents {
        guard data.count <= CertificateFile.limit else { throw KeyFileError.tooLarge }
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN ") {
            return try readPEM(text)
        }
        if SecCertificateCreateWithData(nil, data as CFData) != nil { return KeyFileContents(certificates: [data]) }
        if Self.isPKCS12(data) { return try readPKCS12(data, password: password) }
        return KeyFileContents(privateKey: try Self.privateKey(der: data))
    }

    func write(_ contents: KeyFileContents, as format: KeyFileFormat) throws -> Data {
        switch format {
        case .openSSH, .publicKey:
            guard let key = contents.privateKey else { throw contents.missingKeyError }
            guard format == .publicKey else { return Data(key.openSSH.utf8) }
            return Data((key.publicKey + "\n").utf8)
        case .pem, .p8:
            guard let key = contents.privateKey else { throw contents.missingKeyError }
            guard let pkcs8 = key.pkcs8 else { throw KeyFileError.rsaNeedsOriginal }
            return Data(Self.pem("PRIVATE KEY", pkcs8).utf8)
        case .certificatePEM, .certificateCRT, .certificateDER:
            guard let leaf = contents.certificates.first else { throw KeyFileError.noCertificate }
            if format == .certificateDER { return leaf }
            let certificates = format == .certificatePEM ? contents.certificates : [leaf]
            return Data(certificates.map { Self.pem("CERTIFICATE", $0) }.joined().utf8)
        }
    }

    // MARK: - PEM

    /// Text around the blocks (OpenSSL's "Bag Attributes") is allowed. The first private key and
    /// every certificate are read; public keys, requests and parameters are skipped.
    private func readPEM(_ text: String) throws -> KeyFileContents {
        var contents = KeyFileContents()
        var rest = text[...]
        while let begin = rest.range(of: "-----BEGIN ") {
            rest = rest[begin.upperBound...]
            guard let labelEnd = rest.range(of: "-----") else { throw KeyFileError.damaged }
            let label = String(rest[..<labelEnd.lowerBound])
            // Search after the header: its closing dashes must not double as the footer's.
            guard label.count < 64,
                  let end = rest.range(of: "-----END \(label)-----", range: labelEnd.upperBound..<rest.endIndex)
            else { throw KeyFileError.damaged }
            let body = rest[labelEnd.upperBound..<end.lowerBound]
            rest = rest[end.upperBound...]
            // RFC 1421 header of a passphrase-protected PKCS#1 or SEC1 key.
            if label == "ENCRYPTED PRIVATE KEY" || body.contains("Proc-Type:") {
                contents.hasEncryptedKey = true
                continue
            }
            switch label {
            case "OPENSSH PRIVATE KEY":
                guard contents.privateKey == nil else { continue }
                // ssh rejects CRLF, which files saved on Windows have.
                let block = "-----BEGIN \(label)-----\(body)-----END \(label)-----\n"
                    .replacingOccurrences(of: "\r\n", with: "\n")
                do { contents.privateKey = try Self.privateKey(openSSH: block) }
                catch KeyFileError.encryptedKey { contents.hasEncryptedKey = true }
            case "PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY":
                guard contents.privateKey == nil else { continue }
                contents.privateKey = try Self.privateKey(der: Self.decoded(body))
            case "CERTIFICATE", "X509 CERTIFICATE":
                let der = try Self.decoded(body)
                guard SecCertificateCreateWithData(nil, der as CFData) != nil else { throw KeyFileError.damaged }
                contents.certificates.append(der)
            default: continue
            }
        }
        if contents.privateKey == nil, contents.certificates.isEmpty {
            throw contents.hasEncryptedKey ? KeyFileError.encryptedKey : .unsupported
        }
        return contents
    }

    private static func decoded(_ body: Substring) throws -> Data {
        guard let data = Data(base64Encoded: String(body.filter { !$0.isWhitespace })), !data.isEmpty else {
            throw KeyFileError.damaged
        }
        return data
    }

    private static func pem(_ label: String, _ der: Data) -> String {
        "-----BEGIN \(label)-----\n"
            + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n-----END \(label)-----\n"
    }

    // MARK: - Private keys

    private static func privateKey(openSSH text: String) throws -> KeyFilePrivateKey {
        if let key = OpenSSHKeyCodec.exportable(privateKey: text),
           let imported = OpenSSHKeyCodec.imported(keyType: key.keyType, pkcs8: key.pkcs8, comment: key.comment) {
            // The original text, so an unchanged key exports unchanged.
            return KeyFilePrivateKey(openSSH: text, publicKey: imported.publicKey, pkcs8: key.pkcs8)
        }
        switch OpenSSHKeyCodec.inspect(privateKey: text) {
        case .encrypted: throw KeyFileError.encryptedKey
        case .rsa(let publicKey): return KeyFilePrivateKey(openSSH: text, publicKey: publicKey, pkcs8: nil)
        case nil: throw KeyFileError.damaged
        }
    }

    /// PKCS#8, PKCS#1 or SEC1.
    private static func privateKey(der: Data) throws -> KeyFilePrivateKey {
        if let key = try? P256.Signing.PrivateKey(derRepresentation: der) {
            return try converted("ecdsa-sha2-nistp256", key.derRepresentation)
        }
        if let key = try? P384.Signing.PrivateKey(derRepresentation: der) {
            return try converted("ecdsa-sha2-nistp384", key.derRepresentation)
        }
        if let key = try? P521.Signing.PrivateKey(derRepresentation: der) {
            return try converted("ecdsa-sha2-nistp521", key.derRepresentation)
        }
        if let key = OpenSSHKeyCodec.imported(keyType: "ssh-ed25519", pkcs8: der, comment: nil) {
            return KeyFilePrivateKey(openSSH: key.privateKey, publicKey: key.publicKey, pkcs8: der)
        }
        guard let outer = DER.sequence(der) else { throw KeyFileError.unsupported }
        if outer.map(\.tag) == Array(repeating: DER.integer, count: 9) { return try rsa(pkcs1: der) }
        // PKCS#8: version, AlgorithmIdentifier, OCTET STRING, optional attributes.
        if outer.count >= 3, outer[0].tag == DER.integer, outer[1].tag == DER.sequenceTag, outer[2].tag == DER.octetString,
           let algorithm = DER.elements(outer[1].value), algorithm.first?.value == rsaEncryption {
            return try rsa(pkcs1: outer[2].value)
        }
        // EncryptedPrivateKeyInfo: AlgorithmIdentifier, OCTET STRING.
        if outer.map(\.tag) == [DER.sequenceTag, DER.octetString] { throw KeyFileError.encryptedKey }
        throw KeyFileError.unsupported
    }

    private static func converted(_ type: String, _ pkcs8: Data) throws -> KeyFilePrivateKey {
        guard let key = OpenSSHKeyCodec.imported(keyType: type, pkcs8: pkcs8, comment: nil) else { throw KeyFileError.damaged }
        return KeyFilePrivateKey(openSSH: key.privateKey, publicKey: key.publicKey, pkcs8: pkcs8)
    }

    /// OID 1.2.840.113549.1.1.1 (rsaEncryption), contents only.
    private static let rsaEncryption = Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01])

    private static func rsa(pkcs1: Data) throws -> KeyFilePrivateKey {
        // RSAPrivateKey: version, n, e, d, p, q, dp, dq, qInv. Version 1 (multi-prime) is refused.
        guard let parts = DER.sequence(pkcs1), parts.map(\.tag) == Array(repeating: DER.integer, count: 9),
              parts[0].value == Data([0]) else { throw KeyFileError.unsupported }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        let message = Data("vaultpass key check".utf8)
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes, nil), let publicKey = SecKeyCopyPublicKey(key),
              let publicDER = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              DER.sequence(publicDER)?.map(\.value) == [parts[1].value, parts[2].value],
              let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature, nil)
        else { throw KeyFileError.damaged }
        let integers = parts.map { [UInt8]($0.value) }
        let imported = OpenSSHKeyCodec.importedRSA(n: integers[1], e: integers[2], d: integers[3],
                                                   p: integers[4], q: integers[5], iqmp: integers[8])
        // RFC 8017 §A.1: the algorithm's parameters are NULL.
        let algorithm = DER.encode(DER.sequenceTag, DER.encode(0x06, rsaEncryption) + Data([0x05, 0x00]))
        let pkcs8 = DER.encode(DER.sequenceTag, DER.encode(DER.integer, Data([0])) + algorithm + DER.encode(DER.octetString, pkcs1))
        return KeyFilePrivateKey(openSSH: imported.privateKey, publicKey: imported.publicKey, pkcs8: pkcs8)
    }

    // MARK: - PKCS#12

    /// PFX: version 3, then the authenticated content (RFC 7292 §4). OpenSSL writes BER here with
    /// some tools, so only the version is checked and Security.framework parses the rest.
    private static func isPKCS12(_ data: Data) -> Bool {
        data.first == DER.sequenceTag && data.prefix(16).range(of: Data([0x02, 0x01, 0x03, 0x30])) != nil
    }

    private func readPKCS12(_ data: Data, password: String?) throws -> KeyFileContents {
        // Without `kSecImportToMemoryOnly` macOS would add the identity to the login keychain.
        let options = [kSecImportExportPassphrase: password ?? "", kSecImportToMemoryOnly: true] as CFDictionary
        var items: CFArray?
        switch SecPKCS12Import(data as CFData, options, &items) {
        case errSecSuccess: break
        case errSecAuthFailed, errSecPkcs12VerifyFailure, errSecPassphraseRequired:
            throw password == nil ? KeyFileError.passwordRequired : KeyFileError.wrongPassword
        default: throw KeyFileError.damaged
        }
        guard let first = (items as? [[String: Any]])?.first else { throw KeyFileError.unsupported }
        var contents = KeyFileContents()
        contents.certificates = (first[kSecImportItemCertChain as String] as? [SecCertificate] ?? [])
            .map { SecCertificateCopyData($0) as Data }
        if let value = first[kSecImportItemIdentity as String] {
            // CoreFoundation types cannot be cast conditionally; the key always holds a SecIdentity.
            let identity = value as! SecIdentity
            var key: SecKey?
            guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
                  let raw = SecKeyCopyExternalRepresentation(key, nil) as Data? else { throw KeyFileError.damaged }
            contents.privateKey = try Self.privateKey(external: raw)
        }
        guard contents != KeyFileContents() else { throw KeyFileError.unsupported }
        return contents
    }

    /// `SecKeyCopyExternalRepresentation`: PKCS#1 for RSA, `04 || X || Y || K` for EC.
    private static func privateKey(external raw: Data) throws -> KeyFilePrivateKey {
        guard raw.first == 0x04 else { return try rsa(pkcs1: raw) }
        switch raw.count {
        case 1 + 3 * 32: return try converted("ecdsa-sha2-nistp256", P256.Signing.PrivateKey(x963Representation: raw).derRepresentation)
        case 1 + 3 * 48: return try converted("ecdsa-sha2-nistp384", P384.Signing.PrivateKey(x963Representation: raw).derRepresentation)
        case 1 + 3 * 66: return try converted("ecdsa-sha2-nistp521", P521.Signing.PrivateKey(x963Representation: raw).derRepresentation)
        default: throw KeyFileError.unsupported
        }
    }
}

/// Just enough DER (X.690 §8, §10.1) to split and wrap key containers; no recursion.
nonisolated private enum DER {
    static let integer: UInt8 = 0x02
    static let octetString: UInt8 = 0x04
    static let sequenceTag: UInt8 = 0x30

    typealias Element = (tag: UInt8, value: Data)

    /// The elements of one SEQUENCE that spans all of `data`.
    static func sequence(_ data: Data) -> [Element]? {
        guard let outer = elements(data), outer.count == 1, outer[0].tag == sequenceTag else { return nil }
        return elements(outer[0].value)
    }

    static func elements(_ data: Data) -> [Element]? {
        var bytes = data[...]
        var result: [Element] = []
        while let tag = bytes.popFirst() {
            guard result.count < 16, let first = bytes.popFirst() else { return nil }
            var length = Int(first)
            if first >= 0x80 {
                let count = Int(first) - 0x80
                guard (1...3).contains(count), bytes.count >= count else { return nil }
                length = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                bytes = bytes.dropFirst(count)
            }
            guard length <= bytes.count else { return nil }
            result.append((tag, Data(bytes.prefix(length))))
            bytes = bytes.dropFirst(length)
        }
        return result
    }

    static func encode(_ tag: UInt8, _ value: Data) -> Data {
        var length: [UInt8] = []
        if value.count < 0x80 {
            length = [UInt8(value.count)]
        } else {
            var rest = value.count
            while rest > 0 { length.insert(UInt8(rest & 0xff), at: 0); rest >>= 8 }
            length.insert(0x80 | UInt8(length.count), at: 0)
        }
        return Data([tag] + length) + value
    }
}
