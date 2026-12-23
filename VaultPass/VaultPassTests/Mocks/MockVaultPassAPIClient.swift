import Foundation
@testable import VaultPass

/// Test double for `VaultPassAPIClientProtocol`.
///
/// Configure stubs before calling the SUT; inspect recorded calls after.
actor MockVaultPassAPIClient: VaultPassAPIClientProtocol {

    // MARK: - Configuration state
    // Observations are synchronized across actor and test executors.

    private nonisolated let locked_baseURL = MockLockedValue<URL?>(nil)
    nonisolated var baseURL: URL? {
        get { locked_baseURL.value }
        set { locked_baseURL.value = newValue }
        _modify { yield &locked_baseURL.value }
    }
    private nonisolated let locked_storedAccessToken = MockLockedValue<String?>(nil)
    nonisolated var storedAccessToken: String? {
        get { locked_storedAccessToken.value }
        set { locked_storedAccessToken.value = newValue }
        _modify { yield &locked_storedAccessToken.value }
    }

    // MARK: - Stubs: preLogin

    private nonisolated let locked_preLoginResponse = MockLockedValue<PreLoginResponse?>(nil)
    nonisolated var preLoginResponse: PreLoginResponse? {
        get { locked_preLoginResponse.value }
        set { locked_preLoginResponse.value = newValue }
        _modify { yield &locked_preLoginResponse.value }
    }
    private nonisolated let locked_preLoginShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var preLoginShouldThrow: Error? {
        get { locked_preLoginShouldThrow.value }
        set { locked_preLoginShouldThrow.value = newValue }
        _modify { yield &locked_preLoginShouldThrow.value }
    }

    // MARK: - Stubs: identityToken

    private nonisolated let locked_tokenResponse = MockLockedValue<TokenResponse?>(nil)
    nonisolated var tokenResponse: TokenResponse? {
        get { locked_tokenResponse.value }
        set { locked_tokenResponse.value = newValue }
        _modify { yield &locked_tokenResponse.value }
    }
    private nonisolated let locked_tokenShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var tokenShouldThrow: Error? {
        get { locked_tokenShouldThrow.value }
        set { locked_tokenShouldThrow.value = newValue }
        _modify { yield &locked_tokenShouldThrow.value }
    }
    private nonisolated let locked_tokenTwoFactorProviders = MockLockedValue<[Int]?>(nil)
    nonisolated var tokenTwoFactorProviders: [Int]? {
        get { locked_tokenTwoFactorProviders.value }
        set { locked_tokenTwoFactorProviders.value = newValue }
        _modify { yield &locked_tokenTwoFactorProviders.value }
    }

    // MARK: - Stubs: fetchSync

    private nonisolated let locked_syncResponse = MockLockedValue<SyncResponse?>(nil)
    nonisolated var syncResponse: SyncResponse? {
        get { locked_syncResponse.value }
        set { locked_syncResponse.value = newValue }
        _modify { yield &locked_syncResponse.value }
    }
    private nonisolated let locked_syncShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var syncShouldThrow: Error? {
        get { locked_syncShouldThrow.value }
        set { locked_syncShouldThrow.value = newValue }
        _modify { yield &locked_syncShouldThrow.value }
    }
    private nonisolated let locked_syncDelay = MockLockedValue<TimeInterval>(0)
    nonisolated var syncDelay: TimeInterval {
        get { locked_syncDelay.value }
        set { locked_syncDelay.value = newValue }
        _modify { yield &locked_syncDelay.value }
    }

    // MARK: - Stubs: refreshAccessToken

    private nonisolated let locked_refreshResponse = MockLockedValue<String?>(nil)
    nonisolated var refreshResponse: String? {
        get { locked_refreshResponse.value }
        set { locked_refreshResponse.value = newValue }
        _modify { yield &locked_refreshResponse.value }
    }
    /// A rotated refresh token returned with the new access token (nil: not rotated).
    private nonisolated let locked_rotatedRefreshToken = MockLockedValue<String?>(nil)
    nonisolated var rotatedRefreshToken: String? {
        get { locked_rotatedRefreshToken.value }
        set { locked_rotatedRefreshToken.value = newValue }
    }
    /// Awaited inside `refreshAccessToken`, so a test can hold the request in flight.
    private nonisolated let locked_refreshHook = MockLockedValue<(@Sendable () async -> Void)?>(nil)
    nonisolated var refreshHook: (@Sendable () async -> Void)? {
        get { locked_refreshHook.value }
        set { locked_refreshHook.value = newValue }
    }
    private nonisolated let locked_refreshShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var refreshShouldThrow: Error? {
        get { locked_refreshShouldThrow.value }
        set { locked_refreshShouldThrow.value = newValue }
        _modify { yield &locked_refreshShouldThrow.value }
    }

    // MARK: - Stubs: updateCipher

    private nonisolated let locked_updateCipherResponse = MockLockedValue<RawCipher?>(nil)
    nonisolated var updateCipherResponse: RawCipher? {
        get { locked_updateCipherResponse.value }
        set { locked_updateCipherResponse.value = newValue }
        _modify { yield &locked_updateCipherResponse.value }
    }
    private nonisolated let locked_updateCipherShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var updateCipherShouldThrow: Error? {
        get { locked_updateCipherShouldThrow.value }
        set { locked_updateCipherShouldThrow.value = newValue }
        _modify { yield &locked_updateCipherShouldThrow.value }
    }
    private nonisolated let locked_updateCipherCallCount = MockLockedValue<Int>(0)
    nonisolated var updateCipherCallCount: Int {
        get { locked_updateCipherCallCount.value }
        set { locked_updateCipherCallCount.value = newValue }
        _modify { yield &locked_updateCipherCallCount.value }
    }
    private nonisolated let locked_lastUpdatedCipherId = MockLockedValue<String?>(nil)
    nonisolated var lastUpdatedCipherId: String? {
        get { locked_lastUpdatedCipherId.value }
        set { locked_lastUpdatedCipherId.value = newValue }
        _modify { yield &locked_lastUpdatedCipherId.value }
    }

    nonisolated(unsafe) var afterShareAccepted: (@Sendable () async -> Void)?
    nonisolated(unsafe) var sharedCipherResponse: RawCipher?
    nonisolated(unsafe) var lastSharedCipher: RawCipher?
    nonisolated(unsafe) var lastSharedCollections: [String] = []
    nonisolated(unsafe) var sends: [RawSend] = []
    func shareCipher(id: String, cipher: RawCipher, collectionIds: [String]) async throws -> RawCipher {
        lastSharedCipher = cipher
        lastSharedCollections = collectionIds
        await afterShareAccepted?()
        return sharedCipherResponse ?? cipher
    }
    func listSends() async throws -> [RawSend] { sends }
    func createSend(_ send: RawSend) async throws -> RawSend {
        var result = send
        result.id = "send-id"
        result.accessId = "access-id"
        sends.append(result)
        return result
    }
    func deleteSend(id: String) async throws {
        deletedSendIds.append(id)
        sends.removeAll { $0.id == id }
    }

    // MARK: - Stubs: Send edit and file Sends

    nonisolated(unsafe) var deletedSendIds: [String] = []
    nonisolated(unsafe) var lastUpdatedSend: RawSend?
    nonisolated(unsafe) var removedPasswordSendIds: [String] = []
    nonisolated(unsafe) var lastFileSendRequest: RawSend?
    nonisolated(unsafe) var fileSendUploadType = 0
    nonisolated(unsafe) var uploadSendFileShouldThrow: Error?
    /// Runs after a file Send was created, before the upload (e.g. to switch accounts there).
    nonisolated(unsafe) var afterCreateFileSend: (@Sendable () async -> Void)?
    nonisolated(unsafe) var lastUploadedSendBlob: Data?
    nonisolated(unsafe) var lastUploadedSendFileName: String?
    nonisolated(unsafe) var sendDownloadRequests: [(accessId: String, fileId: String, passwordHash: String?)] = []

    func fetchSend(id: String) async throws -> RawSend {
        guard let send = sends.first(where: { $0.id == id }) else { throw APIError.httpError(statusCode: 404, body: "") }
        return send
    }

    func updateSend(id: String, _ send: RawSend) async throws -> RawSend {
        lastUpdatedSend = send
        guard let index = sends.firstIndex(where: { $0.id == id }) else { throw APIError.httpError(statusCode: 404, body: "") }
        var stored = send
        stored.id = id
        stored.accessId = sends[index].accessId
        stored.file = send.file.map { file in
            var merged = file
            merged.id = sends[index].file?.id
            merged.size = sends[index].file?.size
            merged.sizeName = sends[index].file?.sizeName
            return merged
        }
        // The server keeps the old password when none is sent and stores only its own hash.
        stored.password = send.password.map { "server-hash-of-" + $0 } ?? sends[index].password
        sends[index] = stored
        return stored
    }

    func removeSendPassword(id: String) async throws -> RawSend {
        removedPasswordSendIds.append(id)
        guard let index = sends.firstIndex(where: { $0.id == id }) else { throw APIError.httpError(statusCode: 404, body: "") }
        sends[index].password = nil
        return sends[index]
    }

    func createFileSend(_ send: RawSend) async throws -> SendFileUploadResponse {
        lastFileSendRequest = send
        var stored = send
        stored.id = "file-send-id"
        stored.accessId = "file-access-id"
        stored.fileLength = nil
        stored.file?.id = "file-id"
        stored.file?.size = send.fileLength.map(String.init)
        sends.append(stored)
        await afterCreateFileSend?()
        return SendFileUploadResponse(url: "https://blob.example/upload", fileUploadType: fileSendUploadType,
                                      sendResponse: stored)
    }

    func uploadSendFile(sendId: String, fileId: String, encryptedFileName: String,
                        encryptedBlob: Data, progress: (@Sendable (Double) -> Void)?) async throws {
        if let uploadSendFileShouldThrow { throw uploadSendFileShouldThrow }
        lastUploadedSendBlob = encryptedBlob
        lastUploadedSendFileName = encryptedFileName
        progress?(1)
    }

    func sendFileDownloadURL(accessId: String, fileId: String, passwordHash: String?) async throws -> URL {
        sendDownloadRequests.append((accessId, fileId, passwordHash))
        // Like the server: every access-endpoint call counts.
        if let index = sends.firstIndex(where: { $0.accessId == accessId }) {
            sends[index].accessCount = (sends[index].accessCount ?? 0) + 1
        }
        return URL(string: "https://blob.example/download")!
    }

    // MARK: - Protocol conformance

    func setBaseURL(_ url: URL) {
        baseURL = url
        configuredEnvironment = nil
    }

    /// The whole server configuration last applied (base URL plus overrides).
    nonisolated(unsafe) var configuredEnvironment: ServerEnvironment?

    func setServerEnvironment(_ environment: ServerEnvironment) {
        baseURL = environment.base
        configuredEnvironment = environment
    }

    /// Runs before the token is stored (e.g. a lock that finishes while an unlock restores it).
    var beforeSetAccessToken: (@Sendable () async -> Void)?
    func setBeforeSetAccessToken(_ hook: (@Sendable () async -> Void)?) { beforeSetAccessToken = hook }

    func setAccessToken(_ token: String) async {
        await beforeSetAccessToken?()
        storedAccessToken = token
    }

    func clearAccessToken() {
        storedAccessToken = nil
    }

    func preLogin(email: String) async throws -> PreLoginResponse {
        if let err = preLoginShouldThrow { throw err }
        return preLoginResponse ?? PreLoginResponse(
            kdf: 0, kdfIterations: 600_000, kdfMemory: nil, kdfParallelism: nil
        )
    }

    func identityToken(
        email:             String,
        passwordHash:      String,
        deviceIdentifier:  String,
        twoFactorToken:    String?,
        twoFactorProvider: Int?,
        twoFactorRemember: Bool
    ) async throws -> TokenResponse {
        if let err = tokenShouldThrow { throw err }

        if let providers = tokenTwoFactorProviders, tokenResponse == nil {
            return TokenResponse(
                accessToken:        "",
                refreshToken:       nil,
                tokenType:          "Bearer",
                expiresIn:          0,
                key:                nil,
                privateKey:         nil,
                kdf:                nil,
                kdfIterations:      nil,
                kdfMemory:          nil,
                kdfParallelism:     nil,
                twoFactorToken:     nil,
                twoFactorProviders: providers,
                userId:             nil,
                email:              nil,
                name:               nil
            )
        }

        guard let resp = tokenResponse else {
            throw APIError.baseURLNotSet
        }
        return resp
    }

    private nonisolated let locked_syncHook = MockLockedValue<(@Sendable () async throws -> Void)?>(nil)
    nonisolated var syncHook: (@Sendable () async throws -> Void)? {
        get { locked_syncHook.value }
        set { locked_syncHook.value = newValue }
    }

    func fetchSync() async throws -> SyncResponse {
        try await syncHook?()
        if syncDelay > 0 {
            try await Task.sleep(nanoseconds: UInt64(syncDelay * 1_000_000_000))
        }
        if let err = syncShouldThrow { throw err }
        return syncResponse ?? SyncResponse(
            profile: RawProfile(
                id: "pid", email: "test@example.com", name: nil,
                key: "2.k==", privateKey: nil
            ),
            ciphers: [],
            folders: []
        )
    }

    private(set) var refreshCallCount = 0

    func refreshAccessToken(refreshToken: String) async throws -> (accessToken: String, refreshToken: String?) {
        refreshCallCount += 1
        await refreshHook?()
        if let err = refreshShouldThrow { throw err }
        let token = refreshResponse ?? "refreshed-access-token"
        storedAccessToken = token
        return (token, rotatedRefreshToken)
    }

    private nonisolated let capturedUpdate = MockLockedValue<RawCipher?>(nil)
    nonisolated var lastUpdateBody: RawCipher? { capturedUpdate.value }
    private nonisolated let fetchedCipher = MockLockedValue<RawCipher?>(nil)
    nonisolated var fetchCipherResponse: RawCipher? {
        get { fetchedCipher.value }
        set { fetchedCipher.value = newValue }
    }
    /// Thrown by `fetchCipher` before `fetchCipherResponse` is consulted.
    nonisolated var fetchCipherError: Error? {
        get { locked_fetchCipherError.value }
        set { locked_fetchCipherError.value = newValue }
    }
    private nonisolated let locked_fetchCipherError = MockLockedValue<Error?>(nil)

    func fetchCipher(id: String) async throws -> RawCipher {
        if let fetchCipherError { throw fetchCipherError }
        guard let response = fetchCipherResponse else { throw APIError.decodingFailed }
        return response
    }

    func updateCipher(id: String, cipher: RawCipher) async throws -> RawCipher {
        capturedUpdate.value = cipher
        updateCipherCallCount += 1
        lastUpdatedCipherId = id
        if let err = updateCipherShouldThrow { throw err }
        return updateCipherResponse ?? cipher
    }

    // MARK: - Stubs: updateCipherCollections

    private nonisolated let locked_updateCipherCollectionsCallCount = MockLockedValue<Int>(0)
    nonisolated var updateCipherCollectionsCallCount: Int {
        get { locked_updateCipherCollectionsCallCount.value }
        set { locked_updateCipherCollectionsCallCount.value = newValue }
        _modify { yield &locked_updateCipherCollectionsCallCount.value }
    }
    private nonisolated let locked_lastUpdatedCipherCollections = MockLockedValue<(id: String, collectionIds: [String])?>(nil)
    nonisolated var lastUpdatedCipherCollections: (id: String, collectionIds: [String])? {
        get { locked_lastUpdatedCipherCollections.value }
        set { locked_lastUpdatedCipherCollections.value = newValue }
        _modify { yield &locked_lastUpdatedCipherCollections.value }
    }

    nonisolated var collectionsUpdateError: APIError? {
        get { lockedCollectionsUpdateError.value }
        set { lockedCollectionsUpdateError.value = newValue }
    }
    private nonisolated let lockedCollectionsUpdateError = MockLockedValue<APIError?>(nil)

    func updateCipherCollections(id: String, collectionIds: [String]) async throws {
        updateCipherCollectionsCallCount += 1
        lastUpdatedCipherCollections = (id, collectionIds)
        if let collectionsUpdateError { throw collectionsUpdateError }
    }

    // MARK: - Stubs: createCipher

    private nonisolated let locked_createCipherResponse = MockLockedValue<RawCipher?>(nil)
    nonisolated var createCipherResponse: RawCipher? {
        get { locked_createCipherResponse.value }
        set { locked_createCipherResponse.value = newValue }
        _modify { yield &locked_createCipherResponse.value }
    }
    private nonisolated let locked_createCipherShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var createCipherShouldThrow: Error? {
        get { locked_createCipherShouldThrow.value }
        set { locked_createCipherShouldThrow.value = newValue }
        _modify { yield &locked_createCipherShouldThrow.value }
    }
    private nonisolated let locked_createCipherCallCount = MockLockedValue<Int>(0)
    nonisolated var createCipherCallCount: Int {
        get { locked_createCipherCallCount.value }
        set { locked_createCipherCallCount.value = newValue }
        _modify { yield &locked_createCipherCallCount.value }
    }

    func createCipher(cipher: RawCipher) async throws -> RawCipher {
        createCipherCallCount += 1
        if let err = createCipherShouldThrow { throw err }
        return createCipherResponse ?? cipher
    }

    // MARK: - Stubs: createOrgCipher

    private nonisolated let locked_createOrgCipherResponse = MockLockedValue<RawCipher?>(nil)
    nonisolated var createOrgCipherResponse: RawCipher? {
        get { locked_createOrgCipherResponse.value }
        set { locked_createOrgCipherResponse.value = newValue }
        _modify { yield &locked_createOrgCipherResponse.value }
    }
    private nonisolated let locked_createOrgCipherCallCount = MockLockedValue<Int>(0)
    nonisolated var createOrgCipherCallCount: Int {
        get { locked_createOrgCipherCallCount.value }
        set { locked_createOrgCipherCallCount.value = newValue }
        _modify { yield &locked_createOrgCipherCallCount.value }
    }

    func createOrgCipher(cipher: RawCipher) async throws -> RawCipher {
        createOrgCipherCallCount += 1
        if let err = createCipherShouldThrow { throw err }
        return createOrgCipherResponse ?? cipher
    }

    private(set) var bulkDeletes: [[String]] = []
    func tryBulkDeleteCiphers(ids: [String], permanent: Bool) async throws -> Bool {
        bulkDeletes.append(ids)
        return true
    }

    // MARK: - Stubs: softDeleteCipher

    private nonisolated let locked_softDeleteShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var softDeleteShouldThrow: Error? {
        get { locked_softDeleteShouldThrow.value }
        set { locked_softDeleteShouldThrow.value = newValue }
        _modify { yield &locked_softDeleteShouldThrow.value }
    }
    private nonisolated let locked_softDeleteCallCount = MockLockedValue<Int>(0)
    nonisolated var softDeleteCallCount: Int {
        get { locked_softDeleteCallCount.value }
        set { locked_softDeleteCallCount.value = newValue }
        _modify { yield &locked_softDeleteCallCount.value }
    }
    private nonisolated let locked_lastSoftDeletedId = MockLockedValue<String?>(nil)
    nonisolated var lastSoftDeletedId: String? {
        get { locked_lastSoftDeletedId.value }
        set { locked_lastSoftDeletedId.value = newValue }
        _modify { yield &locked_lastSoftDeletedId.value }
    }

    func softDeleteCipher(id: String) async throws {
        softDeleteCallCount += 1
        lastSoftDeletedId = id
        if let err = softDeleteShouldThrow { throw err }
    }

    // MARK: - Stubs: permanentDeleteCipher

    private nonisolated let locked_permanentDeleteShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var permanentDeleteShouldThrow: Error? {
        get { locked_permanentDeleteShouldThrow.value }
        set { locked_permanentDeleteShouldThrow.value = newValue }
        _modify { yield &locked_permanentDeleteShouldThrow.value }
    }
    private nonisolated let locked_permanentDeleteCallCount = MockLockedValue<Int>(0)
    nonisolated var permanentDeleteCallCount: Int {
        get { locked_permanentDeleteCallCount.value }
        set { locked_permanentDeleteCallCount.value = newValue }
        _modify { yield &locked_permanentDeleteCallCount.value }
    }
    private nonisolated let locked_lastPermanentDeletedId = MockLockedValue<String?>(nil)
    nonisolated var lastPermanentDeletedId: String? {
        get { locked_lastPermanentDeletedId.value }
        set { locked_lastPermanentDeletedId.value = newValue }
        _modify { yield &locked_lastPermanentDeletedId.value }
    }

    func permanentDeleteCipher(id: String) async throws {
        permanentDeleteCallCount += 1
        lastPermanentDeletedId = id
        if let err = permanentDeleteShouldThrow { throw err }
    }

    // MARK: - Stubs: restoreCipher

    private nonisolated let locked_restoreShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var restoreShouldThrow: Error? {
        get { locked_restoreShouldThrow.value }
        set { locked_restoreShouldThrow.value = newValue }
        _modify { yield &locked_restoreShouldThrow.value }
    }
    private nonisolated let locked_restoreCallCount = MockLockedValue<Int>(0)
    nonisolated var restoreCallCount: Int {
        get { locked_restoreCallCount.value }
        set { locked_restoreCallCount.value = newValue }
        _modify { yield &locked_restoreCallCount.value }
    }
    private nonisolated let locked_lastRestoredId = MockLockedValue<String?>(nil)
    nonisolated var lastRestoredId: String? {
        get { locked_lastRestoredId.value }
        set { locked_lastRestoredId.value = newValue }
        _modify { yield &locked_lastRestoredId.value }
    }

    func restoreCipher(id: String) async throws {
        restoreCallCount += 1
        lastRestoredId = id
        if let err = restoreShouldThrow { throw err }
    }

    // MARK: - Stubs: archiveCipher / unarchiveCipher

    private nonisolated let locked_archiveShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var archiveShouldThrow: Error? {
        get { locked_archiveShouldThrow.value }
        set { locked_archiveShouldThrow.value = newValue }
    }
    private nonisolated let locked_archiveCalls = MockLockedValue<[String]>([])
    /// "archive:<id>" or "unarchive:<id>", in call order.
    nonisolated var archiveCalls: [String] {
        get { locked_archiveCalls.value }
        set { locked_archiveCalls.value = newValue }
    }

    func archiveCipher(id: String) async throws {
        archiveCalls.append("archive:\(id)")
        if let err = archiveShouldThrow { throw err }
    }

    func unarchiveCipher(id: String) async throws {
        archiveCalls.append("unarchive:\(id)")
        if let err = archiveShouldThrow { throw err }
    }

    // MARK: - Stubs: attachment endpoints

    private nonisolated let locked_createAttachmentMetadataResponse = MockLockedValue<AttachmentMetadataResponse?>(nil)
    nonisolated var createAttachmentMetadataResponse: AttachmentMetadataResponse? {
        get { locked_createAttachmentMetadataResponse.value }
        set { locked_createAttachmentMetadataResponse.value = newValue }
        _modify { yield &locked_createAttachmentMetadataResponse.value }
    }
    private nonisolated let locked_createAttachmentMetadataShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var createAttachmentMetadataShouldThrow: Error? {
        get { locked_createAttachmentMetadataShouldThrow.value }
        set { locked_createAttachmentMetadataShouldThrow.value = newValue }
        _modify { yield &locked_createAttachmentMetadataShouldThrow.value }
    }
    private nonisolated let locked_createAttachmentMetadataCallCount = MockLockedValue<Int>(0)
    nonisolated var createAttachmentMetadataCallCount: Int {
        get { locked_createAttachmentMetadataCallCount.value }
        set { locked_createAttachmentMetadataCallCount.value = newValue }
        _modify { yield &locked_createAttachmentMetadataCallCount.value }
    }
    private nonisolated let locked_lastAttachmentMetadataRequest = MockLockedValue<AttachmentMetadataRequest?>(nil)
    nonisolated var lastAttachmentMetadataRequest: AttachmentMetadataRequest? {
        get { locked_lastAttachmentMetadataRequest.value }
        set { locked_lastAttachmentMetadataRequest.value = newValue }
        _modify { yield &locked_lastAttachmentMetadataRequest.value }
    }

    /// Runs after attachment metadata was registered, before the blob upload (e.g. to switch accounts).
    nonisolated(unsafe) var afterCreateAttachmentMetadata: (@Sendable () async -> Void)?

    func createAttachmentMetadata(cipherId: String, body: AttachmentMetadataRequest) async throws -> AttachmentMetadataResponse {
        createAttachmentMetadataCallCount += 1
        lastAttachmentMetadataRequest = body
        if let err = createAttachmentMetadataShouldThrow { throw err }
        await afterCreateAttachmentMetadata?()
        return createAttachmentMetadataResponse ?? AttachmentMetadataResponse(
            attachmentId: "att-123",
            url: "https://cdn.example.com/upload-signed",
            fileUploadType: 0
        )
    }

    private nonisolated let locked_uploadBitwardenHostedShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var uploadBitwardenHostedShouldThrow: Error? {
        get { locked_uploadBitwardenHostedShouldThrow.value }
        set { locked_uploadBitwardenHostedShouldThrow.value = newValue }
        _modify { yield &locked_uploadBitwardenHostedShouldThrow.value }
    }
    private nonisolated let locked_uploadBitwardenHostedCallCount = MockLockedValue<Int>(0)
    nonisolated var uploadBitwardenHostedCallCount: Int {
        get { locked_uploadBitwardenHostedCallCount.value }
        set { locked_uploadBitwardenHostedCallCount.value = newValue }
        _modify { yield &locked_uploadBitwardenHostedCallCount.value }
    }
    private nonisolated let locked_lastUploadedCipherId = MockLockedValue<String?>(nil)
    nonisolated var lastUploadedCipherId: String? {
        get { locked_lastUploadedCipherId.value }
        set { locked_lastUploadedCipherId.value = newValue }
        _modify { yield &locked_lastUploadedCipherId.value }
    }
    private nonisolated let locked_lastUploadedAttachmentId = MockLockedValue<String?>(nil)
    nonisolated var lastUploadedAttachmentId: String? {
        get { locked_lastUploadedAttachmentId.value }
        set { locked_lastUploadedAttachmentId.value = newValue }
        _modify { yield &locked_lastUploadedAttachmentId.value }
    }

    private nonisolated let locked_lastUploadedBlob = MockLockedValue<Data?>(nil)
    nonisolated var lastUploadedBlob: Data? {
        get { locked_lastUploadedBlob.value }
        set { locked_lastUploadedBlob.value = newValue }
    }

    func uploadAttachmentBitwardenHosted(cipherId: String, attachmentId: String, encryptedBlob: Data,
                                         progress: (@Sendable (Double) -> Void)?) async throws {
        uploadBitwardenHostedCallCount += 1
        lastUploadedBlob = encryptedBlob
        lastUploadedCipherId = cipherId
        lastUploadedAttachmentId = attachmentId
        if let err = uploadBitwardenHostedShouldThrow { throw err }
        progress?(1)
    }

    private nonisolated let locked_uploadAzureShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var uploadAzureShouldThrow: Error? {
        get { locked_uploadAzureShouldThrow.value }
        set { locked_uploadAzureShouldThrow.value = newValue }
        _modify { yield &locked_uploadAzureShouldThrow.value }
    }
    private nonisolated let locked_uploadAzureCallCount = MockLockedValue<Int>(0)
    nonisolated var uploadAzureCallCount: Int {
        get { locked_uploadAzureCallCount.value }
        set { locked_uploadAzureCallCount.value = newValue }
        _modify { yield &locked_uploadAzureCallCount.value }
    }
    private nonisolated let locked_lastAzureSignedURL = MockLockedValue<URL?>(nil)
    nonisolated var lastAzureSignedURL: URL? {
        get { locked_lastAzureSignedURL.value }
        set { locked_lastAzureSignedURL.value = newValue }
        _modify { yield &locked_lastAzureSignedURL.value }
    }

    func uploadAttachmentAzure(signedURL: URL, encryptedBlob: Data,
                               progress: (@Sendable (Double) -> Void)?) async throws {
        uploadAzureCallCount += 1
        lastUploadedBlob = encryptedBlob
        lastAzureSignedURL = signedURL
        if let err = uploadAzureShouldThrow { throw err }
        progress?(1)
    }

    private nonisolated let locked_fetchAttachmentDownloadURLResponse = MockLockedValue<AttachmentDownloadResponse?>(nil)
    nonisolated var fetchAttachmentDownloadURLResponse: AttachmentDownloadResponse? {
        get { locked_fetchAttachmentDownloadURLResponse.value }
        set { locked_fetchAttachmentDownloadURLResponse.value = newValue }
        _modify { yield &locked_fetchAttachmentDownloadURLResponse.value }
    }
    private nonisolated let locked_fetchAttachmentDownloadURLShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var fetchAttachmentDownloadURLShouldThrow: Error? {
        get { locked_fetchAttachmentDownloadURLShouldThrow.value }
        set { locked_fetchAttachmentDownloadURLShouldThrow.value = newValue }
        _modify { yield &locked_fetchAttachmentDownloadURLShouldThrow.value }
    }
    private nonisolated let locked_fetchAttachmentDownloadURLCallCount = MockLockedValue<Int>(0)
    nonisolated var fetchAttachmentDownloadURLCallCount: Int {
        get { locked_fetchAttachmentDownloadURLCallCount.value }
        set { locked_fetchAttachmentDownloadURLCallCount.value = newValue }
        _modify { yield &locked_fetchAttachmentDownloadURLCallCount.value }
    }

    func fetchAttachmentDownloadURL(cipherId: String, attachmentId: String) async throws -> AttachmentDownloadResponse {
        fetchAttachmentDownloadURLCallCount += 1
        if let err = fetchAttachmentDownloadURLShouldThrow { throw err }
        return fetchAttachmentDownloadURLResponse ?? AttachmentDownloadResponse(url: "https://cdn.example.com/download-signed")
    }

    private nonisolated let locked_deleteAttachmentShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var deleteAttachmentShouldThrow: Error? {
        get { locked_deleteAttachmentShouldThrow.value }
        set { locked_deleteAttachmentShouldThrow.value = newValue }
        _modify { yield &locked_deleteAttachmentShouldThrow.value }
    }
    private nonisolated let locked_deleteAttachmentCallCount = MockLockedValue<Int>(0)
    nonisolated var deleteAttachmentCallCount: Int {
        get { locked_deleteAttachmentCallCount.value }
        set { locked_deleteAttachmentCallCount.value = newValue }
        _modify { yield &locked_deleteAttachmentCallCount.value }
    }
    private nonisolated let locked_lastDeletedAttachmentId = MockLockedValue<String?>(nil)
    nonisolated var lastDeletedAttachmentId: String? {
        get { locked_lastDeletedAttachmentId.value }
        set { locked_lastDeletedAttachmentId.value = newValue }
        _modify { yield &locked_lastDeletedAttachmentId.value }
    }

    /// Runs after the server accepted an attachment delete (e.g. to switch accounts).
    nonisolated(unsafe) var afterDeleteAttachment: (@Sendable () async -> Void)?

    func deleteAttachment(cipherId: String, attachmentId: String) async throws {
        deleteAttachmentCallCount += 1
        lastDeletedAttachmentId = attachmentId
        if let err = deleteAttachmentShouldThrow { throw err }
        await afterDeleteAttachment?()
    }

    private nonisolated let locked_downloadBlobResult = MockLockedValue<Data>(Data())
    nonisolated var downloadBlobResult: Data {
        get { locked_downloadBlobResult.value }
        set { locked_downloadBlobResult.value = newValue }
        _modify { yield &locked_downloadBlobResult.value }
    }
    private nonisolated let locked_downloadBlobShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var downloadBlobShouldThrow: Error? {
        get { locked_downloadBlobShouldThrow.value }
        set { locked_downloadBlobShouldThrow.value = newValue }
        _modify { yield &locked_downloadBlobShouldThrow.value }
    }
    private nonisolated let locked_downloadBlobCallCount = MockLockedValue<Int>(0)
    nonisolated var downloadBlobCallCount: Int {
        get { locked_downloadBlobCallCount.value }
        set { locked_downloadBlobCallCount.value = newValue }
        _modify { yield &locked_downloadBlobCallCount.value }
    }
    /// Sequential results keyed by call count (1-based). Falls back to `downloadBlobResult`.
    private nonisolated let locked_downloadBlobSequence = MockLockedValue<[Int: Result<Data, Error>]>([:])
    nonisolated var downloadBlobSequence: [Int: Result<Data, Error>] {
        get { locked_downloadBlobSequence.value }
        set { locked_downloadBlobSequence.value = newValue }
        _modify { yield &locked_downloadBlobSequence.value }
    }

    func downloadBlob(from url: URL, progress: (@Sendable (Double) -> Void)?) async throws -> Data {
        downloadBlobCallCount += 1
        progress?(1)
        if let seq = downloadBlobSequence[downloadBlobCallCount] {
            return try seq.get()
        }
        if let err = downloadBlobShouldThrow { throw err }
        return downloadBlobResult
    }



    // MARK: - Stubs: Collection CRUD

    private nonisolated let locked_createCollectionResponse = MockLockedValue<RawCollection?>(nil)
    nonisolated var createCollectionResponse: RawCollection? {
        get { locked_createCollectionResponse.value }
        set { locked_createCollectionResponse.value = newValue }
        _modify { yield &locked_createCollectionResponse.value }
    }
    private nonisolated let locked_createCollectionShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var createCollectionShouldThrow: Error? {
        get { locked_createCollectionShouldThrow.value }
        set { locked_createCollectionShouldThrow.value = newValue }
        _modify { yield &locked_createCollectionShouldThrow.value }
    }
    private nonisolated let locked_createCollectionCallCount = MockLockedValue<Int>(0)
    nonisolated var createCollectionCallCount: Int {
        get { locked_createCollectionCallCount.value }
        set { locked_createCollectionCallCount.value = newValue }
        _modify { yield &locked_createCollectionCallCount.value }
    }
    private nonisolated let locked_lastCreateCollectionOrgId = MockLockedValue<String?>(nil)
    nonisolated var lastCreateCollectionOrgId: String? {
        get { locked_lastCreateCollectionOrgId.value }
        set { locked_lastCreateCollectionOrgId.value = newValue }
        _modify { yield &locked_lastCreateCollectionOrgId.value }
    }
    private nonisolated let locked_lastCreateCollectionEncryptedName = MockLockedValue<String?>(nil)
    nonisolated var lastCreateCollectionEncryptedName: String? {
        get { locked_lastCreateCollectionEncryptedName.value }
        set { locked_lastCreateCollectionEncryptedName.value = newValue }
        _modify { yield &locked_lastCreateCollectionEncryptedName.value }
    }

    func createCollection(organizationId: String, encryptedName: String) async throws -> RawCollection {
        createCollectionCallCount += 1
        lastCreateCollectionOrgId = organizationId
        lastCreateCollectionEncryptedName = encryptedName
        if let err = createCollectionShouldThrow { throw err }
        return createCollectionResponse ?? RawCollection(
            id: UUID().uuidString, organizationId: organizationId, name: encryptedName
        )
    }

    private nonisolated let locked_renameCollectionResponse = MockLockedValue<RawCollection?>(nil)
    nonisolated var renameCollectionResponse: RawCollection? {
        get { locked_renameCollectionResponse.value }
        set { locked_renameCollectionResponse.value = newValue }
        _modify { yield &locked_renameCollectionResponse.value }
    }
    private nonisolated let locked_renameCollectionShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var renameCollectionShouldThrow: Error? {
        get { locked_renameCollectionShouldThrow.value }
        set { locked_renameCollectionShouldThrow.value = newValue }
        _modify { yield &locked_renameCollectionShouldThrow.value }
    }
    private nonisolated let locked_renameCollectionCallCount = MockLockedValue<Int>(0)
    nonisolated var renameCollectionCallCount: Int {
        get { locked_renameCollectionCallCount.value }
        set { locked_renameCollectionCallCount.value = newValue }
        _modify { yield &locked_renameCollectionCallCount.value }
    }

    func renameCollection(id: String, organizationId: String, encryptedName: String) async throws -> RawCollection {
        renameCollectionCallCount += 1
        if let err = renameCollectionShouldThrow { throw err }
        return renameCollectionResponse ?? RawCollection(
            id: id, organizationId: organizationId, name: encryptedName
        )
    }

    private nonisolated let locked_deleteCollectionShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var deleteCollectionShouldThrow: Error? {
        get { locked_deleteCollectionShouldThrow.value }
        set { locked_deleteCollectionShouldThrow.value = newValue }
        _modify { yield &locked_deleteCollectionShouldThrow.value }
    }
    private nonisolated let locked_deleteCollectionCallCount = MockLockedValue<Int>(0)
    nonisolated var deleteCollectionCallCount: Int {
        get { locked_deleteCollectionCallCount.value }
        set { locked_deleteCollectionCallCount.value = newValue }
        _modify { yield &locked_deleteCollectionCallCount.value }
    }
    private nonisolated let locked_lastDeleteCollectionId = MockLockedValue<String?>(nil)
    nonisolated var lastDeleteCollectionId: String? {
        get { locked_lastDeleteCollectionId.value }
        set { locked_lastDeleteCollectionId.value = newValue }
        _modify { yield &locked_lastDeleteCollectionId.value }
    }

    func deleteCollection(id: String, organizationId: String) async throws {
        deleteCollectionCallCount += 1
        lastDeleteCollectionId = id
        if let err = deleteCollectionShouldThrow { throw err }
    }

    // MARK: - Stubs: Folder CRUD

    private nonisolated let locked_createFolderResponse = MockLockedValue<RawFolder?>(nil)
    nonisolated var createFolderResponse: RawFolder? {
        get { locked_createFolderResponse.value }
        set { locked_createFolderResponse.value = newValue }
        _modify { yield &locked_createFolderResponse.value }
    }
    private nonisolated let locked_createFolderShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var createFolderShouldThrow: Error? {
        get { locked_createFolderShouldThrow.value }
        set { locked_createFolderShouldThrow.value = newValue }
        _modify { yield &locked_createFolderShouldThrow.value }
    }

    private nonisolated let locked_folderWriteCallCount = MockLockedValue<Int>(0)
    /// Create and update folder requests sent.
    nonisolated var folderWriteCallCount: Int {
        get { locked_folderWriteCallCount.value }
        set { locked_folderWriteCallCount.value = newValue }
        _modify { yield &locked_folderWriteCallCount.value }
    }

    func createFolder(encryptedName: String) async throws -> RawFolder {
        folderWriteCallCount += 1
        if let err = createFolderShouldThrow { throw err }
        return createFolderResponse ?? RawFolder(id: UUID().uuidString, name: encryptedName, revisionDate: nil)
    }

    private nonisolated let locked_updateFolderResponse = MockLockedValue<RawFolder?>(nil)
    nonisolated var updateFolderResponse: RawFolder? {
        get { locked_updateFolderResponse.value }
        set { locked_updateFolderResponse.value = newValue }
        _modify { yield &locked_updateFolderResponse.value }
    }
    private nonisolated let locked_updateFolderShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var updateFolderShouldThrow: Error? {
        get { locked_updateFolderShouldThrow.value }
        set { locked_updateFolderShouldThrow.value = newValue }
        _modify { yield &locked_updateFolderShouldThrow.value }
    }

    func updateFolder(id: String, encryptedName: String) async throws -> RawFolder {
        folderWriteCallCount += 1
        if let err = updateFolderShouldThrow { throw err }
        return updateFolderResponse ?? RawFolder(id: id, name: encryptedName, revisionDate: nil)
    }

    private nonisolated let locked_deleteFolderShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var deleteFolderShouldThrow: Error? {
        get { locked_deleteFolderShouldThrow.value }
        set { locked_deleteFolderShouldThrow.value = newValue }
        _modify { yield &locked_deleteFolderShouldThrow.value }
    }

    func deleteFolder(id: String) async throws {
        if let err = deleteFolderShouldThrow { throw err }
    }

    // MARK: - Stubs: Cipher partial / move

    private nonisolated let locked_updateCipherPartialShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var updateCipherPartialShouldThrow: Error? {
        get { locked_updateCipherPartialShouldThrow.value }
        set { locked_updateCipherPartialShouldThrow.value = newValue }
        _modify { yield &locked_updateCipherPartialShouldThrow.value }
    }

    func updateCipherPartial(id: String, folderId: String?, favorite: Bool) async throws {
        if let err = updateCipherPartialShouldThrow { throw err }
    }

    private nonisolated let locked_moveCiphersShouldThrow = MockLockedValue<Error?>(nil)
    nonisolated var moveCiphersShouldThrow: Error? {
        get { locked_moveCiphersShouldThrow.value }
        set { locked_moveCiphersShouldThrow.value = newValue }
        _modify { yield &locked_moveCiphersShouldThrow.value }
    }

    func moveCiphersToFolder(ids: [String], folderId: String?) async throws {
        if let err = moveCiphersShouldThrow { throw err }
    }

}
