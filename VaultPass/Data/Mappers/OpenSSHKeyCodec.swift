import CryptoKit
import Foundation

/// Moves SSH private keys between the OpenSSH container that VaultPass and Bitwarden store and the
/// PKCS#8 DER that the FIDO Credential Exchange Format carries (CXF `SSHKey.privateKey`).
///
/// - Security goal: carry the same key across formats without changing it. Every key is
///   loaded through CryptoKit, and the public key CryptoKit derives must equal the one stored
///   in the container, so a corrupt or mismatched key is refused rather than half-converted.
///   This type only reads and writes container framing; it implements no cryptography.
/// - Specs: OpenSSH `PROTOCOL.key` (openssh-key-v1), RFC 4251 §5 (string, uint32, mpint),
///   RFC 8709 §4 (ssh-ed25519), RFC 5656 §3.1 (ecdsa-sha2-nistp*), RFC 8410 §7 (Ed25519 in
///   PKCS#8), RFC 5208 §5 / RFC 5915 (EC keys in PKCS#8, produced by CryptoKit).
/// - RSA goes one way, PKCS#1 to OpenSSH (`importedRSA`). The way back needs d mod (p-1) and
///   d mod (q-1), which no Apple framework computes, and this project writes no RSA arithmetic.
/// - Intentionally NOT supported (callers report these as not converted): DSA keys, containers
///   protected by a passphrase (cipher other than "none"), and security-key types (`sk-*`),
///   because each needs code this project has not vetted.
nonisolated enum OpenSSHKeyCodec {
    nonisolated struct Exportable: Equatable {
        /// SSH key type name, for example `ssh-ed25519`.
        let keyType: String
        let pkcs8: Data
        let comment: String?
    }

    nonisolated struct Imported: Equatable {
        /// `-----BEGIN OPENSSH PRIVATE KEY-----` text, unencrypted, as Bitwarden stores it.
        let privateKey: String
        /// `type base64 [comment]`, the authorized_keys form.
        let publicKey: String
    }

    private static let magic = Array("openssh-key-v1".utf8) + [0]
    private static let pemBegin = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let pemEnd = "-----END OPENSSH PRIVATE KEY-----"
    /// RFC 8410 §7: SEQUENCE { INTEGER 0, SEQUENCE { OID 1.3.101.112 }, OCTET STRING { OCTET STRING (32) } }.
    private static let ed25519PKCS8Prefix: [UInt8] = [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
                                                       0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]

    nonisolated private enum Curve: String, CaseIterable {
        case p256 = "nistp256", p384 = "nistp384", p521 = "nistp521"
        var keyType: String { "ecdsa-sha2-" + rawValue }
        var scalarLength: Int {
            switch self {
            case .p256: return 32
            case .p384: return 48
            case .p521: return 66
            }
        }
    }

    // MARK: - OpenSSH → PKCS#8

    static func exportable(privateKey text: String) -> Exportable? {
        guard var outer = reader(text) else { return nil }
        defer { outer.wipe() }
        guard outer.bytes(magic.count) == magic,
              outer.text() == "none", outer.text() == "none", outer.data()?.isEmpty == true,
              outer.uint32() == 1, let publicBlob = outer.data(), let privateBlock = outer.data() else { return nil }
        var inner = Reader(privateBlock)
        defer { inner.wipe() }
        guard let check = inner.uint32(), inner.uint32() == check, let type = inner.text() else { return nil }
        if type == "ssh-ed25519" {
            guard let publicKey = inner.data(), publicKey.count == 32,
                  let secret = inner.data(), secret.count == 64, Array(secret.suffix(32)) == publicKey,
                  let comment = inner.text(), inner.isAtPadding,
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(secret.prefix(32))),
                  Array(key.publicKey.rawRepresentation) == publicKey,
                  publicBlob == string(type) + string(publicKey) else { return nil }
            var pkcs8 = Data(ed25519PKCS8Prefix)
            pkcs8.append(key.rawRepresentation)
            return Exportable(keyType: type, pkcs8: pkcs8, comment: comment.isEmpty ? nil : comment)
        }
        guard let curve = Curve.allCases.first(where: { $0.keyType == type }),
              inner.text() == curve.rawValue, let point = inner.data(), let scalar = inner.mpint(),
              scalar.count <= curve.scalarLength, let comment = inner.text(), inner.isAtPadding else { return nil }
        let padded = Data(repeating: 0, count: curve.scalarLength - scalar.count) + Data(scalar)
        guard let key = ecKey(curve, raw: padded), key.point == Data(point),
              publicBlob == string(type) + string(curve.rawValue) + string(point) else { return nil }
        return Exportable(keyType: type, pkcs8: key.der, comment: comment.isEmpty ? nil : comment)
    }

    // MARK: - PKCS#8 → OpenSSH

    static func imported(keyType: String, pkcs8: Data, comment: String?) -> Imported? {
        let comment = comment ?? ""
        let publicBlob: [UInt8]
        var privateFields: [UInt8]
        if keyType == "ssh-ed25519" {
            let bytes = [UInt8](pkcs8)
            guard bytes.count == ed25519PKCS8Prefix.count + 32, Array(bytes.prefix(ed25519PKCS8Prefix.count)) == ed25519PKCS8Prefix,
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(bytes.suffix(32))) else { return nil }
            let publicKey = [UInt8](key.publicKey.rawRepresentation)
            publicBlob = string(keyType) + string(publicKey)
            privateFields = string(keyType) + string(publicKey) + string([UInt8](key.rawRepresentation) + publicKey)
        } else if let curve = Curve.allCases.first(where: { $0.keyType == keyType }),
                  let key = ecComponents(curve, pkcs8: pkcs8) {
            publicBlob = string(keyType) + string(curve.rawValue) + string(key.point)
            privateFields = string(keyType) + string(curve.rawValue) + string(key.point) + mpint(key.scalar)
        } else {
            return nil
        }
        defer { privateFields.resetAll() }
        return container(keyType: keyType, publicBlob: publicBlob, privateFields: privateFields, comment: comment)
    }

    /// An RSA key from its PKCS#1 integers (RFC 8017 §A.1.2), big-endian. OpenSSH stores
    /// n, e, d, iqmp, p, q; the caller has already checked the key with Security.framework.
    static func importedRSA(n: [UInt8], e: [UInt8], d: [UInt8], p: [UInt8], q: [UInt8], iqmp: [UInt8]) -> Imported {
        let type = "ssh-rsa"
        var fields = string(type) + mpint(n) + mpint(e) + mpint(d) + mpint(iqmp) + mpint(p) + mpint(q)
        defer { fields.resetAll() }
        return container(keyType: type, publicBlob: string(type) + mpint(e) + mpint(n), privateFields: fields, comment: "")
    }

    nonisolated enum Inspection: Equatable {
        case encrypted
        /// An unencrypted RSA container and its authorized_keys line.
        case rsa(publicKey: String)
    }

    /// Recognizes the containers `exportable` does not convert. For RSA only the framing and the
    /// agreement of the public and private modulus are checked, not the factors: Security.framework
    /// cannot load the key without the CRT exponents OpenSSH leaves out.
    static func inspect(privateKey text: String) -> Inspection? {
        guard var outer = reader(text) else { return nil }
        defer { outer.wipe() }
        guard outer.bytes(magic.count) == magic, let cipher = outer.text(), outer.text() != nil, outer.data() != nil,
              outer.uint32() == 1, let publicBlob = outer.data(), let privateBlock = outer.data() else { return nil }
        guard cipher == "none" else { return .encrypted }
        var publicReader = Reader(publicBlob)
        var inner = Reader(privateBlock)
        defer { inner.wipe() }
        guard publicReader.text() == "ssh-rsa", let e = publicReader.mpint(), let n = publicReader.mpint(),
              let check = inner.uint32(), inner.uint32() == check, inner.text() == "ssh-rsa",
              inner.mpint() == n, inner.mpint() == e, n.count >= 128,
              (0..<4).allSatisfy({ _ in inner.mpint()?.isEmpty == false }), let comment = inner.text(), inner.isAtPadding else { return nil }
        return .rsa(publicKey: authorizedKey("ssh-rsa", publicBlob, comment: comment))
    }

    // MARK: - Container

    private static func reader(_ text: String) -> Reader? {
        guard let begin = text.range(of: pemBegin),
              let end = text.range(of: pemEnd, range: begin.upperBound..<text.endIndex),
              let decoded = Data(base64Encoded: String(text[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }))
        else { return nil }
        return Reader([UInt8](decoded))
    }

    private static func authorizedKey(_ type: String, _ blob: [UInt8], comment: String) -> String {
        type + " " + Data(blob).base64EncodedString() + (comment.isEmpty ? "" : " " + comment)
    }

    private static func container(keyType: String, publicBlob: [UInt8], privateFields: [UInt8], comment: String) -> Imported {
        // An unencrypted container still carries a check value; OpenSSH writes a random one.
        let check = UInt32.random(in: .min ... .max)
        var block = uint32(check) + uint32(check) + privateFields + string(comment)
        var pad: UInt8 = 1
        while block.count % 8 != 0 { block.append(pad); pad += 1 }
        var container = magic + string("none") + string("none") + string([UInt8]()) + uint32(1)
            + string(publicBlob) + string(block)
        block.resetAll()
        let encoded = Data(container).base64EncodedString()
        container.resetAll()
        let lines = stride(from: 0, to: encoded.count, by: 70).map { offset -> String in
            let start = encoded.index(encoded.startIndex, offsetBy: offset)
            let stop = encoded.index(start, offsetBy: min(70, encoded.count - offset))
            return String(encoded[start..<stop])
        }
        let privateText = ([pemBegin] + lines + [pemEnd]).joined(separator: "\n") + "\n"
        return Imported(privateKey: privateText, publicKey: authorizedKey(keyType, publicBlob, comment: comment))
    }

    // MARK: - CryptoKit bridges

    /// PKCS#8 DER and uncompressed point (SEC1 §2.3.3) for a raw private scalar.
    private static func ecKey(_ curve: Curve, raw: Data) -> (der: Data, point: Data)? {
        switch curve {
        case .p256:
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) else { return nil }
            return (key.derRepresentation, key.publicKey.x963Representation)
        case .p384:
            guard let key = try? P384.Signing.PrivateKey(rawRepresentation: raw) else { return nil }
            return (key.derRepresentation, key.publicKey.x963Representation)
        case .p521:
            guard let key = try? P521.Signing.PrivateKey(rawRepresentation: raw) else { return nil }
            return (key.derRepresentation, key.publicKey.x963Representation)
        }
    }

    /// Uncompressed point and raw private scalar from PKCS#8 DER.
    private static func ecComponents(_ curve: Curve, pkcs8: Data) -> (point: [UInt8], scalar: [UInt8])? {
        switch curve {
        case .p256:
            guard let key = try? P256.Signing.PrivateKey(derRepresentation: pkcs8) else { return nil }
            return ([UInt8](key.publicKey.x963Representation), [UInt8](key.rawRepresentation))
        case .p384:
            guard let key = try? P384.Signing.PrivateKey(derRepresentation: pkcs8) else { return nil }
            return ([UInt8](key.publicKey.x963Representation), [UInt8](key.rawRepresentation))
        case .p521:
            guard let key = try? P521.Signing.PrivateKey(derRepresentation: pkcs8) else { return nil }
            return ([UInt8](key.publicKey.x963Representation), [UInt8](key.rawRepresentation))
        }
    }

    // MARK: - RFC 4251 §5 encoding

    private static func uint32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    private static func string(_ bytes: [UInt8]) -> [UInt8] { uint32(UInt32(bytes.count)) + bytes }
    private static func string(_ text: String) -> [UInt8] { string(Array(text.utf8)) }

    /// Positive mpint: big-endian, no redundant leading zeros, a 0x00 prefix when the top bit is set.
    private static func mpint(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop(while: { $0 == 0 }))
        if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
        return string(bytes)
    }

    nonisolated private struct Reader {
        private var buffer: [UInt8]
        private var offset = 0
        init(_ bytes: [UInt8]) { buffer = bytes }

        mutating func bytes(_ count: Int) -> [UInt8]? {
            guard count >= 0, offset + count <= buffer.count else { return nil }
            defer { offset += count }
            return Array(buffer[offset..<offset + count])
        }

        mutating func uint32() -> UInt32? {
            guard let raw = bytes(4) else { return nil }
            return raw.reduce(0) { $0 << 8 | UInt32($1) }
        }

        mutating func data() -> [UInt8]? {
            guard let length = uint32(), length <= UInt32(Int32.max) else { return nil }
            return bytes(Int(length))
        }

        mutating func text() -> String? { data().flatMap { String(bytes: $0, encoding: .utf8) } }

        /// Positive mpint magnitude without its sign byte; negative values are refused.
        mutating func mpint() -> [UInt8]? {
            guard let raw = data() else { return nil }
            if let first = raw.first, first & 0x80 != 0 { return nil }
            return Array(raw.drop(while: { $0 == 0 }))
        }

        /// What follows the comment must be the padding 1, 2, 3… (`PROTOCOL.key`); ssh checks it.
        var isAtPadding: Bool {
            // ssh also requires the whole section to fill its 8-byte blocks (cipher "none").
            buffer.count % 8 == 0
                && buffer.dropFirst(offset).enumerated().allSatisfy { Int($0.element) == ($0.offset + 1) & 0xff }
        }

        mutating func wipe() { buffer.resetAll() }
    }
}

nonisolated private extension Array where Element == UInt8 {
    /// Best effort: zeroes this buffer. Copies made by the runtime or CryptoKit are out of reach.
    mutating func resetAll() {
        for index in indices { self[index] = 0 }
    }
}
