import Foundation

/// What a key or certificate file holds, in the forms VaultPass stores and exports.
nonisolated struct KeyFileContents: Equatable, Sendable {
    /// X.509 certificates as DER, leaf first when the file says so.
    var certificates: [Data] = []
    var privateKey: KeyFilePrivateKey?
    /// The file also holds a key with a passphrase, which was left out. Certificates stay usable.
    var hasEncryptedKey = false

    /// Why there is no private key.
    var missingKeyError: KeyFileError { hasEncryptedKey ? .encryptedKey : .noPrivateKey }
}

nonisolated struct KeyFilePrivateKey: Equatable, Sendable {
    /// Unencrypted OpenSSH (`openssh-key-v1`) PEM text, as Bitwarden clients store keys.
    let openSSH: String
    /// `type base64 [comment]`.
    let publicKey: String
    /// PKCS#8 DER. Nil for an RSA key read from an OpenSSH file: that format leaves out two CRT
    /// values PKCS#8 requires, and Apple's frameworks cannot derive them.
    let pkcs8: Data?
}

nonisolated enum KeyFileFormat: String, CaseIterable, Identifiable, Sendable {
    case openSSH, publicKey, pem, p8, certificatePEM, certificateCRT, certificateDER

    static let sshKeyFormats: [Self] = [.openSSH, .pem, .p8, .publicKey]
    static let certificateFormats: [Self] = [.certificatePEM, .certificateCRT, .certificateDER]

    var id: Self { self }

    var isPrivateKey: Bool {
        switch self {
        case .openSSH, .pem, .p8: true
        case .publicKey, .certificatePEM, .certificateCRT, .certificateDER: false
        }
    }

    /// Nil: OpenSSH private keys have no extension by convention.
    var fileExtension: String? {
        switch self {
        case .openSSH: nil
        case .publicKey: "pub"
        case .pem, .certificatePEM: "pem"
        case .p8: "p8"
        case .certificateCRT: "crt"
        case .certificateDER: "cer"
        }
    }

    var title: String {
        switch self {
        case .openSSH: "Private Key (OpenSSH)"
        case .publicKey: "Public Key (.pub)"
        case .pem: "Private Key (.pem)"
        case .p8: "Private Key (.p8)"
        case .certificatePEM: "Certificates (.pem)"
        case .certificateCRT: "Certificate (.crt)"
        case .certificateDER: "Certificate, DER (.cer)"
        }
    }
}

nonisolated enum KeyFileError: LocalizedError, Equatable {
    case tooLarge, unsupported, damaged, encryptedKey, passwordRequired, wrongPassword
    case noPrivateKey, noCertificate, rsaNeedsOriginal

    var errorDescription: String? {
        switch self {
        case .tooLarge: "The file is larger than 32 KiB."
        case .unsupported: "The file has no supported key or certificate. Use OpenSSH, PEM, P8, P12, PFX, CRT, CER or DER with an Ed25519, ECDSA or RSA key."
        case .damaged: "The key is damaged or its parts do not match."
        case .encryptedKey: "The key has a passphrase. Remove it with “ssh-keygen -p” on a copy, then import the copy."
        case .passwordRequired: "The file needs its password."
        case .wrongPassword: "The password is incorrect."
        case .noPrivateKey: "The file has no private key."
        case .noCertificate: "The file has no certificate."
        case .rsaNeedsOriginal: "RSA keys stored in OpenSSH format can only be exported in OpenSSH format."
        }
    }
}

/// Reads and writes key and certificate files. Implemented in the Data layer, the only place that
/// may use the crypto frameworks.
nonisolated protocol KeyFileConverting: Sendable {
    /// - Parameter password: for P12 and PFX files only.
    func read(_ data: Data, password: String?) throws -> KeyFileContents
    func write(_ contents: KeyFileContents, as format: KeyFileFormat) throws -> Data
}
