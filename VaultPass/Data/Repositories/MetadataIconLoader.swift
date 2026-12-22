import Foundation
import os
import os.log

/// Downloads custom item icons from addresses the user or a share supplied.
///
/// - Security goal: an icon URL in a shared item must not turn the Mac into a client for
///   services on its own network (SSRF): loopback admin pages, routers, printers, cloud
///   metadata endpoints. Only public HTTPS hosts are contacted, except the user's own
///   configured server (`setTrustedServer`), which may legitimately be private.
/// - Checks, on the first request and on every redirect:
///   1. HTTPS, no user info, host allowed by `PublicAddressPolicy` (names like `localhost`,
///      `.local`, single labels; IP literals in private, loopback, link-local, unique-local,
///      multicast and special ranges, including IPv4-mapped, NAT64 and 6to4 forms).
///   2. The name is resolved first and refused if any address is non-public.
///   3. After the transfer, the connected address of every transaction in the task metrics
///      must be public; otherwise the body is discarded. This catches DNS rebinding (a name
///      that resolves differently for URLSession than for check 2).
/// - What remains (URLSession does not let a client pin the address it connects to): with
///   rebinding, a GET can still *reach* a private service before check 3 discards the answer,
///   so the attacker learns nothing but the request itself is sent. Through a proxy only the
///   proxy's address is visible, so check 3 cannot see the final target.
/// - No cookies, no stored credentials, no authentication challenges other than server trust,
///   no cache, and no `Referer` (URLSession adds none; redirects are stripped of `Cookie`,
///   `Authorization` and `Referer`). Icon URLs are never logged.
/// - `nonisolated` + `@concurrent`: the download runs on the concurrent pool, never on the main
///   actor. The body is capped per chunk, so an oversized response is cancelled early.
nonisolated final class MetadataIconLoader: NSObject, MetadataIconLoading, Sendable {
    /// The URL is user- or share-supplied, so the response size is untrusted.
    static let maximumBytes = MetadataIconError.maximumBytes

    /// Custom icons from earlier launches, encrypted (see `FaviconDiskCache`), so they show
    /// without a download and stay when their site is unreachable. Nil keeps nothing on disk.
    private let disk: FaviconDiskCache?
    /// Separates these entries from site icons, whose "server" is an https address.
    static let diskNamespace = "custom-icon"

    /// For the demo and fixtures. Each download has a session of its own, so the refusing session
    /// an isolated container uses elsewhere does not cover this loader.
    private let refusesNetwork: Bool

    init(disk: FaviconDiskCache? = nil, refusesNetwork: Bool = false) {
        self.disk = disk
        self.refusesNetwork = refusesNetwork
        super.init()
    }

    private let trustedHosts = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    /// The signed-in account's server hosts, which may be private (self-hosted at home).
    /// Pass nil on sign-out.
    func setTrustedServer(_ environment: ServerEnvironment?) {
        let hosts = environment.map(PublicAddressPolicy.trustedHosts(for:)) ?? []
        trustedHosts.withLock { $0 = hosts }
    }

    /// Convenience for callers that only need the image bytes.
    @concurrent func load(_ url: URL) async -> Data? {
        do { return try await fetch(url) } catch { return nil }   // `fetch` already logged why.
    }

    @concurrent func fetch(_ url: URL) async throws -> Data {
        guard let disk else { return try await download(url) }
        // The current account's rules apply to a saved icon too: one from an earlier trusted
        // private server must not show once that server is no longer trusted.
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              PublicAddressPolicy.allowsHost(url.host, trusted: trustedHosts.withLock { $0 }) else {
            throw MetadataIconError.insecureAddress
        }
        let saved = disk.read(host: url.absoluteString, server: Self.diskNamespace)
        if let saved, !saved.isStale { return saved.data }
        // Taken before the download: a sign-out meanwhile makes the disk copy refuse the write.
        let epoch = disk.currentEpoch
        do {
            let data = try await download(url)
            // Only images: an error page saved here would hide the icon for the whole lifetime.
            if FaviconLoader.thumbnail(data) != nil {
                disk.write(data, host: url.absoluteString, server: Self.diskNamespace, epoch: epoch)
            }
            return data
        } catch MetadataIconError.unavailable {
            guard let saved else { throw MetadataIconError.unavailable }
            return saved.data
        }
    }

    @concurrent private func download(_ url: URL) async throws -> Data {
        guard !refusesNetwork else { throw MetadataIconError.unavailable }
        let trusted = trustedHosts.withLock { $0 }
        let logger = Logger(subsystem: "com.vaultpass", category: "MetadataIcon")
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              PublicAddressPolicy.allowsHost(url.host, trusted: trusted),
              PublicAddressPolicy.resolvesOnlyToAllowedAddresses(url.host, trusted: trusted) else {
            logger.info("Custom icon refused: address not allowed")
            throw MetadataIconError.insecureAddress
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let download = IconDownload(limit: Self.maximumBytes, trusted: trusted)
        // A nil delegate queue gives the session its own serial queue for all callbacks.
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            return try await withTaskCancellationHandler {
                try await download.run(session.dataTask(with: request))
            } onCancel: {
                session.invalidateAndCancel()
            }
        } catch let error as MetadataIconError {
            logger.info("Custom icon refused: \(String(describing: error), privacy: .public)")
            throw error
        } catch {
            logger.info("Custom icon download failed: \(String(describing: type(of: error)), privacy: .public)")
            throw MetadataIconError.unavailable
        }
    }
}

/// One download's state. URLSession calls every delegate method on the session's serial
/// delegate queue, and `lock` guards the hand-off with `run`, hence `@unchecked Sendable`.
/// The result is released only after both the completion and the task metrics arrived and
/// the metrics show public connected addresses.
nonisolated final class IconDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let trusted: Set<String>
    private let lock = NSLock()
    private var data = Data()
    private var failure: MetadataIconError?
    private var continuation: CheckedContinuation<Data, Error>?
    private var completed = false
    private var completionError: Error?
    private var metricsChecked = false

    init(limit: Int, trusted: Set<String>) {
        self.limit = limit
        self.trusted = trusted
    }

    /// The redirect target with credentials and identifying headers removed, or nil when the
    /// target is not allowed. Same rules as the first request.
    static func sanitizedRedirect(_ request: URLRequest, trusted: Set<String>) -> URLRequest? {
        guard let url = request.url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              PublicAddressPolicy.allowsHost(url.host, trusted: trusted) else { return nil }
        var next = request
        next.httpShouldHandleCookies = false
        for header in ["Cookie", "Authorization", "Proxy-Authorization", "Referer"] {
            next.setValue(nil, forHTTPHeaderField: header)
        }
        return next
    }

    func run(_ task: URLSessionDataTask) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme?.lowercased() == "https" else {
            // A refused redirect arrives here as its 3xx response; keep the more precise reason.
            lock.withLock { if failure == nil { failure = .unavailable } }
            return completionHandler(.cancel)
        }
        guard http.expectedContentLength <= Int64(limit) else {
            lock.withLock { failure = .tooLarge }
            return completionHandler(.cancel)
        }
        if http.expectedContentLength > 0 {
            lock.withLock { data.reserveCapacity(Int(http.expectedContentLength)) }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        // Content-Length can be absent or wrong; enforce the cap on what actually arrives.
        let exceeded = lock.withLock { () -> Bool in
            guard failure == nil else { return true }
            guard data.count + chunk.count <= limit else { failure = .tooLarge; return true }
            data.append(chunk)
            return false
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let next = Self.sanitizedRedirect(request, trusted: trusted)
            .flatMap { PublicAddressPolicy.resolvesOnlyToAllowedAddresses($0.url?.host, trusted: trusted) ? $0 : nil }
        if next == nil { lock.withLock { failure = .insecureAddress } }
        completionHandler(next)
    }

    /// Only server trust is evaluated (by the system). No password, client certificate or
    /// NTLM/Kerberos identity is ever offered to an icon host.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let connections = metrics.transactionMetrics
            .filter { $0.resourceFetchType == .networkLoad }
            .map { PublicAddressPolicy.ObservedConnection(host: $0.request.url?.host, remoteAddress: $0.remoteAddress,
                                                          isProxy: $0.isProxyConnection) }
        let allowed = PublicAddressPolicy.connectionsAreAllowed(connections, trusted: trusted)
        lock.withLock {
            if !allowed { failure = .insecureAddress }
            metricsChecked = true
        }
        finishIfReady()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock {
            completed = true
            completionError = error
        }
        finishIfReady()
    }

    /// Metrics and completion can arrive in either order; the body is released only after both.
    private func finishIfReady() {
        let (continuation, result) = lock.withLock { () -> (CheckedContinuation<Data, Error>?, Result<Data, Error>?) in
            guard completed, metricsChecked, let pending = self.continuation else { return (nil, nil) }
            self.continuation = nil
            if let failure { data.wipe(); return (pending, .failure(failure)) }
            if completionError != nil { return (pending, .failure(MetadataIconError.unavailable)) }
            let body = data
            data = Data()
            return (pending, .success(body))
        }
        if let continuation, let result { continuation.resume(with: result) }
    }
}

// MARK: - PublicAddressPolicy

/// Which hosts and addresses outgoing icon requests may reach.
///
/// Ranges refused (RFC 6890 special-purpose registries and their IPv6 embeddings):
/// IPv4 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.0.0/24, 192.0.2/24,
/// 192.88.99/24, 192.168/16, 198.18/15, 198.51.100/24, 203.0.113/24, 224/4, 240/4;
/// IPv6 ::, ::1, ::/96 (compatible), ::ffff:0:0/96 and 64:ff9b::/96 and 2002::/16 (checked by
/// their embedded IPv4), 64:ff9b:1::/48, 100::/64, 2001::/32 (Teredo), 2001:db8::/32,
/// fc00::/7, fe80::/10, fec0::/10, ff00::/8. IPv4 literals are parsed like the resolver does
/// (`inet_aton`: `127.1`, `0x7f000001`, `2130706433` are all loopback).
nonisolated enum PublicAddressPolicy {
    nonisolated struct ObservedConnection: Sendable, Equatable {
        let host: String?
        let remoteAddress: String?
        let isProxy: Bool
    }

    /// Name suffixes that never denote a public Internet host (RFC 6761, RFC 6762, RFC 8375 and
    /// common private conventions).
    private static let privateSuffixes = ["localhost", "local", "localdomain", "internal", "intranet",
                                          "lan", "home", "home.arpa", "corp", "private", "test", "invalid"]

    static func normalized(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        if let zone = value.firstIndex(of: "%") { value = String(value[..<zone]) }
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    /// Hosts of the user's own server, exempt from the public-address rule.
    static func trustedHosts(for environment: ServerEnvironment) -> Set<String> {
        let urls = [environment.base, environment.apiURL, environment.identityURL, environment.iconsURL]
        return Set(urls.compactMap { $0.host }.map(normalized).filter { !$0.isEmpty })
    }

    /// The host may be contacted: the user's own server, a public IP literal, or a public name.
    static func allowsHost(_ host: String?, trusted: Set<String>) -> Bool {
        guard let host else { return false }
        let value = normalized(host)
        guard !value.isEmpty else { return false }
        if trusted.contains(value) { return true }
        if let address = ipAddress(value) { return isPublic(address) }
        return isPublicName(value)
    }

    /// For favicon lookups: a public DNS name, never an address, port or path.
    static func isPublicDomainName(_ host: String) -> Bool {
        let value = normalized(host)
        guard ipAddress(value) == nil,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }) else {
            return false
        }
        return isPublicName(value)
    }

    /// Resolves `host` and refuses it when any address is non-public. Resolution failures are
    /// left to URLSession (it fails the same way); the connected-address check still applies.
    static func resolvesOnlyToAllowedAddresses(_ host: String?, trusted: Set<String>) -> Bool {
        guard let host else { return false }
        let value = normalized(host)
        if trusted.contains(value) || ipAddress(value) != nil { return true }   // Literal already checked.
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(value, nil, &hints, &list) == 0, let first = list else { return true }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            if let address = bytes(of: entry.pointee.ai_addr), !isPublic(address) { return false }
            cursor = entry.pointee.ai_next
        }
        return true
    }

    /// Every network connection must have reached a public address (or the user's server).
    static func connectionsAreAllowed(_ connections: [ObservedConnection], trusted: Set<String>) -> Bool {
        for connection in connections {
            if let host = connection.host, trusted.contains(normalized(host)) { continue }
            // Behind a proxy the connected address is the proxy's; the target cannot be checked.
            if connection.isProxy { continue }
            guard let remote = connection.remoteAddress, let address = ipAddress(normalized(remote)),
                  isPublic(address) else { return false }
        }
        return true
    }

    // MARK: Names

    private static func isPublicName(_ name: String) -> Bool {
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty),
              !name.contains(where: { $0.isWhitespace || $0 == "/" || $0 == ":" || $0 == "@" }) else { return false }
        return !privateSuffixes.contains { name == $0 || name.hasSuffix("." + $0) }
    }

    // MARK: Addresses

    /// 4 or 16 bytes in network order, or nil when `value` is not an IP literal.
    static func ipAddress(_ value: String) -> [UInt8]? {
        if value.contains(":") {
            var address = in6_addr()
            guard inet_pton(AF_INET6, value, &address) == 1 else { return nil }
            return withUnsafeBytes(of: &address) { Array($0) }
        }
        // `inet_aton` accepts the shorthand forms resolvers accept (127.1, hex, one 32-bit number).
        guard value.first?.isNumber == true else { return nil }
        var address = in_addr()
        guard inet_aton(value, &address) != 0 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    static func isPublic(_ address: [UInt8]) -> Bool {
        switch address.count {
        case 4: return isPublicIPv4(address)
        case 16: return isPublicIPv6(address)
        default: return false
        }
    }

    private static func isPublicIPv4(_ a: [UInt8]) -> Bool {
        switch (a[0], a[1], a[2]) {
        case (0, _, _), (10, _, _), (127, _, _): return false
        case (100, 64...127, _): return false
        case (169, 254, _): return false
        case (172, 16...31, _): return false
        case (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _): return false
        case (198, 18...19, _), (198, 51, 100), (203, 0, 113): return false
        case (224..., _, _): return false   // Multicast, reserved, broadcast.
        default: return true
        }
    }

    private static func isPublicIPv6(_ a: [UInt8]) -> Bool {
        let first10Zero = a[0..<10].allSatisfy { $0 == 0 }
        if first10Zero && a[10] == 0xFF && a[11] == 0xFF { return isPublicIPv4(Array(a[12..<16])) }  // ::ffff:0:0/96
        if a[0..<12].allSatisfy({ $0 == 0 }) { return false }   // ::, ::1, IPv4-compatible ::/96
        if a[0] == 0x00, a[1] == 0x64, a[2] == 0xFF, a[3] == 0x9B {                       // NAT64
            if a[4..<12].allSatisfy({ $0 == 0 }) { return isPublicIPv4(Array(a[12..<16])) }  // 64:ff9b::/96
            return false                                                                  // 64:ff9b:1::/48
        }
        if a[0] == 0x01, a[1] == 0x00, a[2..<8].allSatisfy({ $0 == 0 }) { return false }  // 100::/64 discard
        if a[0] == 0x20, a[1] == 0x01, a[2] == 0x00, a[3] == 0x00 { return false }       // 2001::/32 Teredo
        if a[0] == 0x20, a[1] == 0x01, a[2] == 0x0D, a[3] == 0xB8 { return false }       // 2001:db8::/32
        if a[0] == 0x20, a[1] == 0x02 { return isPublicIPv4(Array(a[2..<6])) }           // 2002::/16 6to4
        if a[0] & 0xFE == 0xFC { return false }                                            // fc00::/7
        if a[0] == 0xFE, a[1] & 0xC0 == 0x80 || a[1] & 0xC0 == 0xC0 { return false }      // fe80::/10, fec0::/10
        if a[0] == 0xFF { return false }                                                   // multicast
        return true
    }

    private static func bytes(of socketAddress: UnsafeMutablePointer<sockaddr>?) -> [UInt8]? {
        guard let socketAddress else { return nil }
        switch Int32(socketAddress.pointee.sa_family) {
        case AF_INET:
            return socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                var address = pointer.pointee.sin_addr
                return withUnsafeBytes(of: &address) { Array($0) }
            }
        case AF_INET6:
            return socketAddress.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                var address = pointer.pointee.sin6_addr
                return withUnsafeBytes(of: &address) { Array($0) }
            }
        default:
            return nil
        }
    }
}
