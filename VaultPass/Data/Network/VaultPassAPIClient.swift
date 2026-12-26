import Foundation
import Synchronization
import os.log

// MARK: - Protocol

/// Bitwarden REST API client for auth and vault sync operations.
///
/// All requests include the `X-Client-Version` and `Bitwarden-Client-Version` headers.
/// The identity token request additionally sends `client_id` and `deviceType` as form parameters.
/// Reference: https://contributing.bitwarden.com/architecture/adr/integration-identifiers/
/// Missing or invalid headers result in `400 Bad Request` / `403 Forbidden` from the server.
///
/// Implemented as an `actor` to serialise the mutable `baseURL` and `accessToken` state.
protocol VaultPassAPIClientProtocol: Actor {
    /// Organizations whose key changed since it was pinned, and the items in them; writes
    /// into them are refused (personal folder and favorite flags excepted).
    func setUntrustedOrganizations(_ ids: Set<String>, cipherIDs: Set<String>)

    /// The base URL configured by `AuthRepositoryImpl` after the user enters their server address.
    var baseURL: URL? { get }

    /// Stores the base URL; sets up derived endpoint URLs.
    func setBaseURL(_ url: URL)

    /// Points the client at an account's whole server configuration: the base URL plus any
    /// separate API and identity hosts (`ServerURLOverrides`).
    func setServerEnvironment(_ environment: ServerEnvironment)

    /// Stores the access token used for subsequent authenticated requests.
    /// Async so test doubles can suspend here, as a real lock can race this call.
    func setAccessToken(_ token: String) async

    /// Clears the in-memory access token.
    ///
    /// - Security goal: removes the bearer token from memory on sign-out so it cannot
    ///   be read from a heap dump after the session ends (Constitution §III).
    func clearAccessToken()

    /// POST `/accounts/prelogin` — returns KDF parameters for the given email.
    /// Used to derive the master key before posting credentials to `/connect/token`.
    ///
    /// No authentication required; sends only the email address.
    func preLogin(email: String) async throws -> PreLoginResponse

    /// POST `/connect/token` — exchanges a hashed password (or TOTP code) for tokens.
    ///
    /// The request is `application/x-www-form-urlencoded` as required by the OAuth2 spec.
    /// On a 2FA challenge the server returns HTTP 400 with `TwoFactorProviders` in the body;
    /// the caller should inspect `TokenResponse.twoFactorProviders` and handle accordingly.
    ///
    /// - Parameters:
    ///   - email:              The user's email address.
    ///   - passwordHash:       Base64-encoded server authentication hash (from `makeServerHash`).
    ///   - deviceIdentifier:   UUID uniquely identifying this installation (persisted in Keychain).
    ///   - twoFactorToken:     TOTP code from the authenticator app, if completing a 2FA challenge.
    ///   - twoFactorProvider:  Numeric 2FA provider identifier (0 = authenticatorApp).
    ///   - twoFactorRemember:  When true, requests a `TwoFactorToken` cookie for future logins.
    func identityToken(
        email:              String,
        passwordHash:       String,
        deviceIdentifier:   String,
        twoFactorToken:     String?,
        twoFactorProvider:  Int?,
        twoFactorRemember:  Bool
    ) async throws -> TokenResponse

    /// GET `/sync?excludeDomains=false` — returns the full encrypted vault and the
    /// account's equivalent domains.
    ///
    /// Requires a valid `Authorization: Bearer <accessToken>` header.
    /// Throws `SyncError.unauthorized` on HTTP 401.
    func fetchSync() async throws -> SyncResponse

    /// POST `/identity/connect/token` with `grant_type=refresh_token` — exchanges a refresh token
    /// for a new access token. Updates the stored access token on success.
    ///
    /// - Returns: A tuple of (newAccessToken, newRefreshToken). The refresh token may be nil
    ///   if the server does not rotate it.
    func refreshAccessToken(refreshToken: String) async throws -> (accessToken: String, refreshToken: String?)

    /// PUT `/api/ciphers/{id}` — updates an existing cipher with re-encrypted field values.
    ///
    /// Requires a valid `Authorization: Bearer <accessToken>` header.
    /// The request body is a JSON-encoded `RawCipher` with all sensitive fields re-encrypted
    /// as EncStrings (type-2 AES-256-CBC + HMAC-SHA256).
    /// On success the server returns the updated cipher, which is decoded back into `RawCipher`.
    ///
    /// Reference: Bitwarden Server API PUT /api/ciphers/{id}
    func updateCipher(id: String, cipher: RawCipher) async throws -> RawCipher
    func fetchCipher(id: String) async throws -> RawCipher

    /// PUT `/api/ciphers/{id}/collections` — updates the collection membership of an org cipher.
    ///
    /// `PUT /api/ciphers/{id}` does not change collection assignments — this endpoint must be
    /// called separately whenever `collectionIds` changes. Passing an empty array moves the
    /// item to the org's Default collection.
    ///
    /// Reference: Bitwarden Server API PUT /api/ciphers/{id}/collections
    func updateCipherCollections(id: String, collectionIds: [String]) async throws

    /// False means no change was attempted or the route is unsupported. Errors must not be replayed.
    func tryBulkDeleteCiphers(ids: [String], permanent: Bool) async throws -> Bool

    /// PUT `/api/ciphers/{id}/delete` — soft-deletes a cipher by moving it to Trash.
    ///
    /// Sets `deletedDate` on the server. The item remains in the user's vault data and
    /// can be restored. Bitwarden cloud auto-purges trashed items after 30 days server-side;
    /// self-hosted Vaultwarden only auto-purges if `TRASH_AUTO_DELETE_DAYS` is configured.
    ///
    /// Note: `DELETE /api/ciphers/{id}` is the *permanent* delete endpoint — do NOT use it
    /// for soft-delete. The soft-delete endpoint is `PUT /api/ciphers/{id}/delete`.
    ///
    /// Reference: Bitwarden Server API PUT /api/ciphers/{id}/delete
    func softDeleteCipher(id: String) async throws

    /// DELETE `/api/ciphers/{id}` — permanently deletes a cipher.
    ///
    /// **Irreversible.** Removes the cipher from the server entirely.
    /// Used only when deleting an item that is already in Trash.
    ///
    /// Reference: Bitwarden Server API DELETE /api/ciphers/{id}
    func permanentDeleteCipher(id: String) async throws

    /// PUT `/api/ciphers/{id}/restore` — restores a trashed cipher to the active vault.
    ///
    /// Clears `deletedDate` on the server. The item becomes visible in the active vault again.
    ///
    /// Reference: Bitwarden Server API PUT /api/ciphers/{id}/restore
    func restoreCipher(id: String) async throws

    /// PUT `/api/ciphers/{id}/archive` — sets `archivedDate`; `/unarchive` clears it.
    /// See `VaultPassAPIClientImpl.archiveCipher` for the API reference and unsupported servers.
    func archiveCipher(id: String) async throws
    func unarchiveCipher(id: String) async throws

    /// POST `/api/ciphers` — creates a new cipher with encrypted field values.
    ///
    /// Requires a valid `Authorization: Bearer <accessToken>` header.
    /// The request body is a JSON-encoded `RawCipher`. The server assigns the ID and timestamps.
    /// On success the server returns the created cipher, decoded back into `RawCipher`.
    func createCipher(cipher: RawCipher) async throws -> RawCipher

    /// POST `/api/ciphers/create` — creates an org-scoped cipher.
    ///
    /// Used for items belonging to an organization (when `cipher.organizationId != nil`).
    /// The body must include `collectionIds[]` so the server assigns the item to the
    /// specified collections.
    ///
    /// Reference: Bitwarden Server API POST /api/ciphers/create
    func createOrgCipher(cipher: RawCipher) async throws -> RawCipher

    func shareCipher(id: String, cipher: RawCipher, collectionIds: [String]) async throws -> RawCipher
    func listSends() async throws -> [RawSend]
    func createSend(_ send: RawSend) async throws -> RawSend
    func deleteSend(id: String) async throws

    // MARK: - Send endpoints (Bitwarden Server SendsController)

    /// GET `/api/sends/{id}` — the owner's current copy, used before editing.
    func fetchSend(id: String) async throws -> RawSend
    /// PUT `/api/sends/{id}` — edits name, text, dates, limits and flags. A nil `password`
    /// keeps the existing one; removal uses `removeSendPassword(id:)`.
    func updateSend(id: String, _ send: RawSend) async throws -> RawSend
    /// PUT `/api/sends/{id}/remove-password`.
    func removeSendPassword(id: String) async throws -> RawSend
    /// POST `/api/sends/file/v2` — registers a file Send and returns where to upload its blob.
    func createFileSend(_ send: RawSend) async throws -> SendFileUploadResponse
    /// POST `/api/sends/{id}/file/{fileId}` — direct (fileUploadType 0) multipart upload.
    func uploadSendFile(sendId: String, fileId: String, encryptedFileName: String,
                        encryptedBlob: Data, progress: (@Sendable (Double) -> Void)?) async throws
    /// POST `/api/sends/{accessId}/access/file/{fileId}` — anonymous access endpoint that returns a
    /// signed download URL. The server counts this as one access of the Send.
    func sendFileDownloadURL(accessId: String, fileId: String, passwordHash: String?) async throws -> URL

    // MARK: - Attachment endpoints

    /// POST `/api/ciphers/{cipherId}/attachment/v2` — creates attachment metadata on the server.
    ///
    /// Returns the attachment ID, a signed upload URL (or Bitwarden-hosted URL for fileUploadType 0),
    /// and the file upload type (0 = Bitwarden-hosted, 1 = Azure blob storage).
    ///
    /// Reference: Bitwarden Server API POST /api/ciphers/{id}/attachment/v2
    func createAttachmentMetadata(cipherId: String, body: AttachmentMetadataRequest) async throws -> AttachmentMetadataResponse

    /// POST `/api/ciphers/{cipherId}/attachment/{attachmentId}` — uploads a file blob via multipart.
    ///
    /// Used when `fileUploadType == 0` (Bitwarden-hosted storage).
    /// The encrypted blob is sent as the `data` field of a multipart/form-data body.
    /// `progress` receives the sent fraction (0...1) from URLSession; it may be called off the main actor.
    func uploadAttachmentBitwardenHosted(cipherId: String, attachmentId: String, encryptedBlob: Data,
                                         progress: (@Sendable (Double) -> Void)?) async throws

    /// PUT `<signedURL>` with `x-ms-blob-type: BlockBlob` — uploads to Azure Blob Storage.
    ///
    /// Used when `fileUploadType == 1` (Azure). The signed URL is provided by the v2 metadata response.
    /// The request body is the raw encrypted blob with the Azure-required header.
    /// Also used for file Sends stored in Azure.
    func uploadAttachmentAzure(signedURL: URL, encryptedBlob: Data,
                               progress: (@Sendable (Double) -> Void)?) async throws

    /// GET `/api/ciphers/{cipherId}/attachment/{attachmentId}` — fetches a fresh signed download URL.
    ///
    /// Returns an `AttachmentDownloadResponse` containing the signed URL valid for a limited time.
    /// Called when `Attachment.url` is nil or returns HTTP 403.
    func fetchAttachmentDownloadURL(cipherId: String, attachmentId: String) async throws -> AttachmentDownloadResponse

    /// DELETE `/api/ciphers/{cipherId}/attachment/{attachmentId}` — deletes an attachment.
    func deleteAttachment(cipherId: String, attachmentId: String) async throws

    /// GET `<signedURL>` — downloads the raw encrypted blob from a signed URL.
    ///
    /// Used by `AttachmentRepositoryImpl` to fetch attachment blobs. Routed through the
    /// API client (rather than `URLSession.shared`) so tests can mock the download path
    /// and the shared session configuration (timeouts, etc.) is applied.
    func downloadBlob(from url: URL, progress: (@Sendable (Double) -> Void)?) async throws -> Data

    // MARK: - File-based transfers
    //
    // Large blobs move between disk and network without being held in memory. The encrypted
    // file is created by `EncryptedFileStream` in a private scratch folder.

    /// Like `uploadAttachmentBitwardenHosted(…encryptedBlob:…)`, streaming the multipart body from disk.
    func uploadAttachmentBitwardenHosted(cipherId: String, attachmentId: String, encryptedFileURL: URL,
                                         progress: (@Sendable (Double) -> Void)?) async throws
    /// Like `uploadAttachmentAzure(…encryptedBlob:…)`, uploading straight from the file.
    func uploadAttachmentAzure(signedURL: URL, encryptedFileURL: URL,
                               progress: (@Sendable (Double) -> Void)?) async throws
    /// Like `uploadSendFile(…encryptedBlob:…)`, streaming the multipart body from disk.
    func uploadSendFile(sendId: String, fileId: String, encryptedFileName: String,
                        encryptedFileURL: URL, progress: (@Sendable (Double) -> Void)?) async throws
    /// Downloads a blob into `destination`, which must not exist yet. The file is created 0600.
    func downloadBlob(from url: URL, to destination: URL,
                      progress: (@Sendable (Double) -> Void)?) async throws
    /// Like `downloadBlob(from:to:progress:)`, refusing a body larger than the size the
    /// server announced in the item (`expectedBytes`) plus encryption overhead.
    func downloadBlob(from url: URL, to destination: URL, expectedBytes: Int?,
                      progress: (@Sendable (Double) -> Void)?) async throws

    // MARK: - Folder CRUD

    /// POST `/api/folders` — creates a new folder with an encrypted name.
    func createFolder(encryptedName: String) async throws -> RawFolder

    /// PUT `/api/folders/{id}` — renames a folder with an encrypted name.
    func updateFolder(id: String, encryptedName: String) async throws -> RawFolder

    /// DELETE `/api/folders/{id}` — permanently deletes a folder.
    /// Items in the folder are unfoldered, not deleted.
    func deleteFolder(id: String) async throws

    // MARK: - Cipher partial / move

    /// PUT `/ciphers/{id}/partial` — updates folderId and favorite without re-encrypting.
    func updateCipherPartial(id: String, folderId: String?, favorite: Bool) async throws

    /// PUT `/ciphers/move` — bulk-moves ciphers to a folder.
    func moveCiphersToFolder(ids: [String], folderId: String?) async throws

    // MARK: - Collection CRUD

    /// POST `/api/organizations/{orgId}/collections` — creates a new collection.
    ///
    /// - Parameters:
    ///   - organizationId: The org the collection belongs to.
    ///   - encryptedName: The collection name encrypted with the org's symmetric key.
    func createCollection(organizationId: String, encryptedName: String) async throws -> RawCollection

    /// PUT `/api/organizations/{orgId}/collections/{id}` — renames an existing collection.
    func renameCollection(id: String, organizationId: String, encryptedName: String) async throws -> RawCollection

    /// DELETE `/api/organizations/{orgId}/collections/{id}` — deletes a collection.
    func deleteCollection(id: String, organizationId: String) async throws

}

// MARK: - Wire Models

/// Response from POST `/accounts/prelogin`.
///
/// Contains the KDF parameters needed to derive the master key locally.
/// `kdfMemory` and `kdfParallelism` are only present when `kdf == 1` (Argon2id).
nonisolated struct PreLoginResponse: Codable {
    let kdf:            Int
    let kdfIterations:  Int
    let kdfMemory:      Int?
    let kdfParallelism: Int?

    var kdfParams: KdfParams {
        KdfParams(
            type:        kdf == 1 ? .argon2id : .pbkdf2,
            iterations:  kdfIterations,
            memory:      kdfMemory,
            parallelism: kdfParallelism
        )
    }

    // Vaultwarden/Bitwarden returns camelCase keys matching the property names,
    // so no custom CodingKeys needed — synthesized conformance handles it.
}

/// Response from POST `/connect/token`.
///
/// On success, contains access + refresh tokens and the encrypted vault key.
/// On a 2FA challenge, `twoFactorProviders` is non-nil and `accessToken` will be empty/absent.
nonisolated struct TokenResponse: Codable {
    let accessToken:        String
    let refreshToken:       String?
    let tokenType:          String
    let expiresIn:          Int
    /// The encrypted user key (EncString). Present on success; used to initialize vault crypto.
    let key:                String?
    /// The encrypted RSA private key (EncString). Used for org cipher decryption (not v1).
    let privateKey:         String?
    let kdf:                Int?
    let kdfIterations:      Int?
    let kdfMemory:          Int?
    let kdfParallelism:     Int?
    /// Device remember token returned when `twoFactorRemember == true`.
    let twoFactorToken:     String?
    /// Non-nil when the server requires 2FA; lists available provider type numbers.
    let twoFactorProviders: [Int]?
    let userId:             String?
    let email:              String?
    let name:               String?

    enum CodingKeys: String, CodingKey {
        case accessToken        = "access_token"
        case refreshToken       = "refresh_token"
        case tokenType          = "token_type"
        case expiresIn          = "expires_in"
        case key                = "Key"
        case privateKey         = "PrivateKey"
        case kdf                = "Kdf"
        case kdfIterations      = "KdfIterations"
        case kdfMemory          = "KdfMemory"
        case kdfParallelism     = "KdfParallelism"
        case twoFactorToken     = "TwoFactorToken"
        case twoFactorProviders = "TwoFactorProviders"
        case userId             = "UserId"
        case email              = "Email"
        case name               = "Name"
    }
}

// MARK: - Identity Token Semantic Errors

/// Semantic errors from the `/connect/token` endpoint, distinct from raw transport errors.
///
/// The Bitwarden identity service returns HTTP 400 for both wrong passwords and 2FA challenges;
/// `IdentityTokenError` models the meaningful distinctions so the repository layer can act on them.
nonisolated enum IdentityTokenError: Error, Equatable {
    /// The server requires two-factor authentication before issuing a token.
    /// `providers` is the list of available 2FA type numbers (0 = authenticatorApp, etc.).
    case twoFactorRequired(providers: [Int])
    /// The submitted TOTP code (or remember-device token) was rejected by the server.
    case twoFactorCodeInvalid
    /// Email or password is incorrect (HTTP 400 `invalid_grant` without 2FA challenge).
    case invalidCredentials
}

// MARK: - Errors

/// Errors thrown by `VaultPassAPIClientImpl` at the transport layer.
///
/// Higher-level semantic errors (e.g. `.invalidCredentials`, `.unauthorized`) are mapped
/// by the repository layer (`AuthRepositoryImpl`, `SyncRepositoryImpl`) from these raw codes.
nonisolated enum APIError: Error, Equatable {
    /// The HTTP response status code indicates failure.
    case httpError(statusCode: Int, body: String)
    /// The response body could not be decoded into the expected type.
    case decodingFailed
    /// `setBaseURL` was never called before making a request.
    case baseURLNotSet
    /// The response body passed the byte limit for its endpoint and was discarded.
    case responseTooLarge
    /// The server redirected to another host or to plain HTTP; the request was stopped.
    case untrustedRedirect
    /// The organization's key changed since it was pinned; writes into it are paused.
    case organizationKeyChanged
    /// A request was about to leave over plain HTTP.
    case insecureConnection
}

extension APIError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .httpError(let statusCode, let body):
            return body.isEmpty ? "Server error \(statusCode)." : "Server error \(statusCode): \(body)"
        case .decodingFailed:
            return "The server response could not be read. Please try again."
        case .baseURLNotSet:
            return "No server URL is configured."
        case .responseTooLarge:
            return "The server sent more data than expected. The response was discarded."
        case .untrustedRedirect:
            return "The server redirected VaultPass to another address. The request was stopped so your sign-in token stays with your server."
        case .organizationKeyChanged:
            return "This organization's encryption key changed since VaultPass last used it. Saving into it is paused until you confirm the new key."
        case .insecureConnection:
            return "VaultPass only connects to your server over HTTPS."
        }
    }
}

// MARK: - Attachment wire models

/// Request body for POST `/api/ciphers/{id}/attachment/v2`.
///
/// `fileName` is an EncString (encrypted). `key` is the per-attachment key wrapped as
/// an EncString. Both are produced by `AttachmentRepositoryImpl` before sending.
///
/// Reference: Bitwarden Server API POST /api/ciphers/{id}/attachment/v2
nonisolated struct AttachmentMetadataRequest: Encodable {
    let fileName:     String    // EncString
    let key:          String    // EncString — per-attachment key wrapped with cipher key
    let fileSize:     Int
    let adminRequest: Bool      // always false for personal vault

    // Server expects camelCase — synthesized Encodable matches.
}

/// Response from POST `/api/ciphers/{id}/attachment/v2`.
///
/// `fileUploadType`: 0 = Bitwarden-hosted (POST to API), 1 = Azure (PUT to signed URL).
/// `url` is the signed upload destination (Azure) or the API upload endpoint (Bitwarden-hosted).
/// `attachmentId` is the server-assigned ID for the new attachment.
nonisolated struct AttachmentMetadataResponse: Decodable {
    let attachmentId:   String
    let url:            String
    let fileUploadType: Int
}

/// Response from GET `/api/ciphers/{id}/attachment/{attachmentId}`.
///
/// Contains a fresh signed download URL for the encrypted blob.
nonisolated struct AttachmentDownloadResponse: Decodable {
    let url: String
}

/// Test doubles and clients without organization pinning need no bookkeeping.
extension VaultPassAPIClientProtocol {
    func tryBulkDeleteCiphers(ids: [String], permanent: Bool) async throws -> Bool { false }
}

extension VaultPassAPIClientProtocol {
    func setUntrustedOrganizations(_ ids: Set<String>, cipherIDs: Set<String>) {}
    func downloadBlob(from url: URL, to destination: URL, expectedBytes: Int?,
                      progress: (@Sendable (Double) -> Void)?) async throws {
        try await downloadBlob(from: url, to: destination, progress: progress)
    }
}

// MARK: - Implementation

/// URLSession-backed Bitwarden API client.
///
/// All requests include the required Bitwarden client identification headers:
/// - `X-Client-Version: "2024.12.0"` (version string, required by upstream Bitwarden)
/// - `Bitwarden-Client-Version: "2024.12.0"` (>= 2024.12.0 required for SSH key support on Vaultwarden)
///
/// The identity token request additionally sends these as form body parameters:
/// - `client_id: "desktop"`   (registered client identifier)
/// - `deviceType: "7"`        (7 = macOS desktop, per Bitwarden DeviceType enum)
///
/// Header requirements: https://contributing.bitwarden.com/architecture/adr/integration-identifiers/
/// DeviceType enum values: https://github.com/bitwarden/server/blob/main/src/Core/Enums/DeviceType.cs
/// Per-endpoint response byte limits. Bodies are streamed and abandoned past the limit, so
/// a hostile server cannot exhaust memory.
nonisolated enum ResponseLimit {
    /// The whole vault: generous for 5,000+ items with long notes.
    static let sync = 256 * 1024 * 1024
    /// Every other JSON endpoint (one cipher, folder, send list, token).
    static let standard = 16 * 1024 * 1024
    /// Error bodies are shown to the user; longer text is cut.
    static let errorText = 1_000
    /// Attachments and Send files, whatever their announced size.
    static let download = 1024 * 1024 * 1024
    /// Over the announced plaintext size: IV, padding and MAC (64 bytes), with room for
    /// servers that report a rounded size.
    static let downloadMargin = 1024 * 1024

    static func download(expected: Int?) -> Int {
        guard let expected, expected >= 0 else { return download }
        return min(download, expected + downloadMargin)
    }
}

actor VaultPassAPIClientImpl: VaultPassAPIClientProtocol {

    // MARK: - Private state

    private(set) var baseURL: URL?
    /// Separate API / identity hosts of the active account, if its server has them.
    private(set) var serverOverrides: ServerURLOverrides?
    var accessToken: String?  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
    /// Changes on lock, sign-out and server change, so a request from an ended session is
    /// neither refreshed nor repeated.
    var sessionEpoch: UInt64 = 0  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
    private var refreshAuthorization: (@Sendable (_ rejectedToken: String) async throws -> Void)?
    private var onSessionExpired: (@MainActor @Sendable () -> Void)?
    private var reportedExpiryEpoch: UInt64?
    private var untrustedOrganizations: Set<String> = []
    private var untrustedCiphers: Set<String> = []
    /// Signed upload URL → item, so a blob upload is checked like its metadata request.
    var uploadOwners: [String: String] = [:]  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.

    let session:   URLSession  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
    let logger:    Logger = Logger(  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        subsystem: "com.vaultpass",
        category:  "VaultPassAPIClient"
    )

    // MARK: - Bitwarden client identification headers
    // These are mandatory on every request to the Bitwarden identity + API services.
    // deviceType 7 = macOS desktop per the Bitwarden DeviceType enum:
    // https://github.com/bitwarden/server/blob/main/src/Core/Enums/DeviceType.cs
    enum ClientHeaders {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        #if os(iOS)
        // The server registers "mobile" for phone clients; 1 = iOS in the same DeviceType enum.
        static let clientId      = "mobile"
        static let deviceType    = "1"
        #else
        static let clientId      = "desktop"
        static let deviceType    = "7"
        #endif
        // Vaultwarden gates SSH key ciphers (type 5) behind >= 2024.12.0.
        static let clientVersion = "2024.12.0"
        static let userAgent     = "VaultPass/2024.12.0"
    }

    // MARK: - Init

    /// Folder for multipart bodies built from encrypted files; tests pass their own.
    let scratch: TransferScratch  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.

    init(session: URLSession = .shared, scratch: TransferScratch = .standard) {
        self.session = session
        self.scratch = scratch
    }

    // MARK: - Configuration

    func setBaseURL(_ url: URL) {
        // A rejected request for the old server must never be repeated with a newer token.
        if baseURL != url || serverOverrides != nil { sessionEpoch &+= 1 }
        baseURL = url
        // A bare base URL means the server's default paths; overrides of another server
        // must not carry over to it.
        serverOverrides = nil
    }

    func setServerEnvironment(_ environment: ServerEnvironment) {
        // Fix: switching and unlocking set only the base URL, so accounts with separate API or
        // identity hosts sent their requests to `<base>/api` and `<base>/identity` instead.
        let changed = baseURL != environment.base || serverOverrides != environment.overrides
        baseURL = environment.base
        serverOverrides = environment.overrides
        if changed { sessionEpoch &+= 1 }
    }

    /// Where `api/…` paths go: the API override when the account has one, else `<base>/api`.
    /// The rule is `ServerEnvironment.apiURL`, so the client and the settings agree.
    func apiRoot(_ base: URL) -> URL {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        ServerEnvironment(base: base, overrides: serverOverrides).apiURL
    }

    /// Where `identity/…` paths go: the identity override, else `<base>/identity`.
    func identityRoot(_ base: URL) -> URL {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        ServerEnvironment(base: base, overrides: serverOverrides).identityURL
    }

    func setAccessToken(_ token: String) {
        accessToken = token
    }

    func clearAccessToken() {
        sessionEpoch &+= 1
        accessToken = nil
        untrustedOrganizations = []
        untrustedCiphers = []
        uploadOwners = [:]
    }

    /// Installs the one token refresh used by every authenticated request. It must share a
    /// refresh between concurrent callers, persist rotated tokens and throw
    /// `SyncError.unauthorized` only for a rejected refresh token.
    func setAuthorizationRefresher(_ refresher: @escaping @Sendable (_ rejectedToken: String) async throws -> Void) {
        refreshAuthorization = refresher
    }

    /// Called once per session when the refresh token is rejected outside a sync. Sync callers
    /// receive `SyncError.unauthorized` and end the session themselves.
    func setSessionExpiredHandler(_ handler: @escaping @MainActor @Sendable () -> Void) {
        onSessionExpired = handler
    }

    func setUntrustedOrganizations(_ ids: Set<String>, cipherIDs: Set<String>) {
        untrustedOrganizations = ids
        untrustedCiphers = cipherIDs
    }

    /// Org-key pinning (see `OrganizationKeyPins`): a substituted key must not receive data.
    func requireTrustedOrganization(_ id: String?) throws {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        if let id, untrustedOrganizations.contains(id) {
            logger.error("Write into an organization with a changed key refused")
            throw APIError.organizationKeyChanged
        }
    }

    /// Item-scoped writes (attachments, collections, delete, restore) name only the item.
    func requireTrustedCipher(_ cipherId: String) throws {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        if untrustedCiphers.contains(cipherId) {
            logger.error("Write into an organization item with a changed key refused")
            throw APIError.organizationKeyChanged
        }
    }

    func requireTrustedUpload(_ signedURL: URL) throws {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        if let owner = uploadOwners[signedURL.absoluteString] { try requireTrustedCipher(owner) }
    }

    nonisolated enum Transfer {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        case load(limit: Int)
        case uploadData(Data, progress: (@Sendable (Double) -> Void)?)
        case uploadFile(URL, progress: (@Sendable (Double) -> Void)?)
    }

    private func transfer(_ request: URLRequest, _ kind: Transfer) async throws -> (Data, URLResponse) {
        switch kind {
        case .load(let limit):
            return try await load(request, limit: limit)
        case .uploadData(let body, let progress):
            try Self.requireHTTPS(request)
            return try await session.upload(for: request, from: body, delegate: TransferProgressDelegate(handler: progress))
        case .uploadFile(let url, let progress):
            try Self.requireHTTPS(request)
            return try await session.upload(for: request, fromFile: url, delegate: TransferProgressDelegate(handler: progress))
        }
    }

    /// Uploads carry the bearer token or a signed URL, so the rule of `load` applies to them too.
    private static func requireHTTPS(_ request: URLRequest) throws {
        guard request.url?.scheme?.lowercased() == "https" else { throw APIError.insecureConnection }
    }

    /// Sends `request`; on an explicit 401 refreshes the access token and sends it once more.
    ///
    /// - Only a received 401 is repeated: the server refused the token before doing any work.
    ///   A timeout or lost response is thrown as is, because a write may already have run.
    /// - Requests without the bearer token (prelogin, login, token refresh, signed upload URLs)
    ///   never refresh, so a refresh cannot start another one.
    /// - A second 401 is returned to the caller; there is no loop.
    /// - Nothing is refreshed or repeated once the session ended (`sessionEpoch`).
    func send(_ request: URLRequest, _ kind: Transfer,  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
                      callerEndsSession: Bool = false) async throws -> (Data, URLResponse) {
        let epoch = sessionEpoch
        let first = try await transfer(request, kind)
        let prefix = "Bearer "
        guard (first.1 as? HTTPURLResponse)?.statusCode == 401,
              let refreshAuthorization, epoch == sessionEpoch,
              let header = request.value(forHTTPHeaderField: "Authorization"), header.hasPrefix(prefix) else { return first }
        try Task.checkCancellation()

        let rejected = String(header.dropFirst(prefix.count))
        // A different current token means another request already refreshed it.
        if accessToken == rejected {
            logger.info("Access token rejected; refreshing it once")
            do {
                try await refreshAuthorization(rejected)
            } catch SyncError.unauthorized {
                if !callerEndsSession, epoch == sessionEpoch, reportedExpiryEpoch != epoch {
                    reportedExpiryEpoch = epoch
                    await onSessionExpired?()
                }
                throw SyncError.unauthorized
            }
        }
        try Task.checkCancellation()
        guard epoch == sessionEpoch, let token = accessToken else { throw SyncError.sessionChanged }
        var retry = request
        retry.setValue(prefix + token, forHTTPHeaderField: "Authorization")
        return try await transfer(retry, kind)
    }

    /// Streams the response with a byte limit and a redirect guard.
    ///
    /// - Security goal: a hostile or compromised server must not exhaust memory with an
    ///   endless body, and a redirect must not carry the bearer token (or the login hash) to
    ///   another host or to plain HTTP. Redirects are allowed only to HTTPS on the same host
    ///   and port; anything else stops the request.
    func load(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        // Tokens and login hashes never travel over plain HTTP, whatever base URL was set.
        guard request.url?.scheme?.lowercased() == "https" else {
            logger.error("Refused a request that was not HTTPS")
            throw APIError.insecureConnection
        }
        // Chunks arrive as URLSession delivers them (no per-byte iteration), so a
        // 100 MB sync body costs one append per network read.
        return try await BoundedTransfer(limit: limit, redirects: .sameHost).run(request, session: session)
    }

    /// Error text from the server, bounded for display.
    static func errorText(_ data: Data) -> String {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        String(String(decoding: data.prefix(ResponseLimit.errorText * 4), as: UTF8.self).prefix(ResponseLimit.errorText))
    }

    // MARK: - Private helpers

    /// Adds `Authorization: Bearer <accessToken>` when a token is set: the one place for the
    /// header every authenticated endpoint used to set itself. Unauthenticated requests
    /// (prelogin, identity token) never call it.
    func authorize(_ request: inout URLRequest) {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        if let token = accessToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    /// Builds a `URLRequest` pre-loaded with mandatory Bitwarden client identification headers.
    func baseRequest(url: URL) -> URLRequest {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        var req = URLRequest(url: url)
        req.setValue(ClientHeaders.userAgent,     forHTTPHeaderField: "User-Agent")
        req.setValue("application/json",          forHTTPHeaderField: "Accept")
        req.setValue(ClientHeaders.clientVersion, forHTTPHeaderField: "X-Client-Version")
        req.setValue(ClientHeaders.clientVersion, forHTTPHeaderField: "Bitwarden-Client-Version")
        return req
    }

    /// Sends `request`, checks the HTTP status code, and decodes the JSON response body.
    ///
    /// - Throws: `APIError.httpError` on non-2xx status codes; `APIError.decodingFailed` on JSON errors.
    func perform<T: Decodable>(request: URLRequest, limit: Int = ResponseLimit.standard,  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
                                       callerEndsSession: Bool = false) async throws -> T {
        let (data, response) = try await send(request, .load(limit: limit), callerEndsSession: callerEndsSession)

        guard let http = response as? HTTPURLResponse else {
            throw APIError.httpError(statusCode: 0, body: "")
        }

        logger.debug("[\(http.statusCode)] \(request.httpMethod ?? "?") \(request.url?.path ?? "")")
        if DebugConfig.isEnabled {
            logger.debug("[debug] perform [\(http.statusCode)] \(request.httpMethod ?? "?") \(request.url?.absoluteString ?? "", privacy: .private) responseBytes=\(data.count, privacy: .private)")
        }

        guard (200..<300).contains(http.statusCode) else {
            let body = Self.errorText(data)
            // Scrub: do not log response body (may contain tokens or error details with PII).
            logger.error("HTTP \(http.statusCode) for \(request.url?.path ?? "unknown")")
            if DebugConfig.isEnabled {
                // Log only top-level JSON keys on error, never values.
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let keys = json.keys.sorted().joined(separator: ", ")
                    logger.debug("[debug] error body keys: [\(keys, privacy: .private)]")
                } else {
                    logger.debug("[debug] error body (non-JSON, \(data.count, privacy: .private) bytes)")
                }
            }
            throw APIError.httpError(statusCode: http.statusCode, body: body)
        }

        do {
            let decoded = try JSONDecoder().decode(T.self, from: data)
            if var sync = decoded as? SyncResponse {
                sync.encryptedPayload = data
                guard let result = sync as? T else { throw APIError.decodingFailed }
                return result
            }
            if DebugConfig.isEnabled {
                logger.debug("[debug] decoded \(T.self, privacy: .private) OK")
            }
            return decoded
        } catch {
            logger.error("Decoding failed for \(T.self)")
            if DebugConfig.isEnabled {
                logger.debug("[debug] response decoding failed")
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let keys = json.keys.sorted().joined(separator: ", ")
                    logger.debug("[debug] response body keys: [\(keys, privacy: .private)]")
                } else {
                    logger.debug("[debug] non-JSON response omitted")
                }
            }
            throw APIError.decodingFailed
        }
    }

    /// Sends `request` and checks the HTTP status code, discarding the response body.
    ///
    /// Used for endpoints that return 200/204 with no meaningful response body
    /// (soft-delete, restore, purge). Throws `APIError.httpError` on non-2xx responses.
    func performEmpty(request: URLRequest) async throws {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        let (data, response) = try await send(request, .load(limit: ResponseLimit.standard))

        guard let http = response as? HTTPURLResponse else {
            throw APIError.httpError(statusCode: 0, body: "")
        }

        logger.debug("[\(http.statusCode)] \(request.httpMethod ?? "?") \(request.url?.path ?? "")")

        guard (200..<300).contains(http.statusCode) else {
            let body = Self.errorText(data)
            logger.error("HTTP \(http.statusCode) for \(request.url?.path ?? "unknown")")
            throw APIError.httpError(statusCode: http.statusCode, body: body)
        }
    }

    /// Character set safe for `application/x-www-form-urlencoded` values.
    ///
    /// Must be RFC 3986 unreserved characters only: `A-Z a-z 0-9 - _ . ~`
    /// `.urlQueryAllowed` is intentionally NOT used here because it permits `+`, `=`, and `&`,
    /// which are field separators in form encoding.  In particular, a `+` in a value is decoded
    /// as a space by all HTTP servers — this would silently corrupt a base64 password hash that
    /// contains `+` or ends with `=` padding.
    private static let formValueAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    /// Encodes a `[String: String]` dictionary as `application/x-www-form-urlencoded` data.
    func formEncoded(_ params: [String: String]) -> Data {  // Internal, not private: used by the extensions in VaultPassAPIClient+*.swift.
        params
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: Self.formValueAllowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: Self.formValueAllowed) ?? value
                return "\(k)=\(v)"
            }
            .joined(separator: "&")
            .data(using: .utf8) ?? Data()
    }
}

extension VaultPassAPIClientProtocol {
    func fetchCipher(id: String) async throws -> RawCipher { throw APIError.decodingFailed }

    // Progress-free forms keep call sites that do not show progress short.
    func uploadAttachmentBitwardenHosted(cipherId: String, attachmentId: String, encryptedBlob: Data) async throws {
        try await uploadAttachmentBitwardenHosted(cipherId: cipherId, attachmentId: attachmentId,
                                                  encryptedBlob: encryptedBlob, progress: nil)
    }
    func uploadAttachmentAzure(signedURL: URL, encryptedBlob: Data) async throws {
        try await uploadAttachmentAzure(signedURL: signedURL, encryptedBlob: encryptedBlob, progress: nil)
    }
    func downloadBlob(from url: URL) async throws -> Data {
        try await downloadBlob(from: url, progress: nil)
    }

    // In-memory fallbacks for conformers without streaming (test doubles). The real client
    // implements all four without loading the whole blob.
    func uploadAttachmentBitwardenHosted(cipherId: String, attachmentId: String, encryptedFileURL: URL,
                                         progress: (@Sendable (Double) -> Void)?) async throws {
        try await uploadAttachmentBitwardenHosted(cipherId: cipherId, attachmentId: attachmentId,
                                                  encryptedBlob: Data(contentsOf: encryptedFileURL),
                                                  progress: progress)
    }
    func uploadAttachmentAzure(signedURL: URL, encryptedFileURL: URL,
                               progress: (@Sendable (Double) -> Void)?) async throws {
        try await uploadAttachmentAzure(signedURL: signedURL, encryptedBlob: Data(contentsOf: encryptedFileURL),
                                        progress: progress)
    }
    func uploadSendFile(sendId: String, fileId: String, encryptedFileName: String,
                        encryptedFileURL: URL, progress: (@Sendable (Double) -> Void)?) async throws {
        try await uploadSendFile(sendId: sendId, fileId: fileId, encryptedFileName: encryptedFileName,
                                 encryptedBlob: Data(contentsOf: encryptedFileURL), progress: progress)
    }
    func downloadBlob(from url: URL, to destination: URL,
                      progress: (@Sendable (Double) -> Void)?) async throws {
        let data = try await downloadBlob(from: url, progress: progress)
        try TransferScratch.createPrivateFile(at: destination)
        try data.write(to: destination)
    }
}
