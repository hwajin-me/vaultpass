import XCTest
@testable import VaultPass

/// Custom icon and favicon requests may only reach public Internet hosts (or the user's own
/// server). Unrun when written (no build allowed in the worker).
final class PublicAddressPolicyTests: XCTestCase {
    private let none: Set<String> = []

    func testPrivateAndSpecialIPv4AddressesAreRefused() {
        for host in ["127.0.0.1", "127.1", "2130706433", "0x7f000001", "0.0.0.0", "10.1.2.3", "172.16.0.1",
                     "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1", "198.18.0.1",
                     "224.0.0.1", "255.255.255.255", "192.0.2.1"] {
            XCTAssertFalse(PublicAddressPolicy.allowsHost(host, trusted: none), host)
        }
    }

    func testPrivateAndSpecialIPv6AddressesAreRefused() {
        for host in ["[::1]", "::1", "::", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1", "fec0::1",
                     "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:7f00:1", "64:ff9b::a00:1", "2002:c0a8:101::1",
                     "2001:db8::1", "fe80::1%en0"] {
            XCTAssertFalse(PublicAddressPolicy.allowsHost(host, trusted: none), host)
        }
    }

    func testPublicAddressesAndNamesAreAllowed() {
        for host in ["93.184.216.34", "1.1.1.1", "2606:4700:4700::1111", "[2606:4700:4700::1111]",
                     "::ffff:93.184.216.34", "example.com", "icons.example.org", "EXAMPLE.COM."] {
            XCTAssertTrue(PublicAddressPolicy.allowsHost(host, trusted: none), host)
        }
    }

    func testLocalNamesAreRefused() {
        for host in ["localhost", "LOCALHOST", "api.localhost", "printer.local", "nas.local.", "intranet",
                     "router", "service.internal", "box.home.arpa", "host.lan", "", " "] {
            XCTAssertFalse(PublicAddressPolicy.allowsHost(host, trusted: none), host)
        }
        XCTAssertFalse(PublicAddressPolicy.allowsHost(nil, trusted: none))
    }

    func testTheUsersOwnServerIsExempt() {
        let trusted = PublicAddressPolicy.trustedHosts(for: ServerEnvironment(base: URL(string: "https://vault.home.lan")!))
        XCTAssertTrue(PublicAddressPolicy.allowsHost("vault.home.lan", trusted: trusted))
        XCTAssertTrue(PublicAddressPolicy.allowsHost("VAULT.HOME.LAN", trusted: trusted))
        XCTAssertFalse(PublicAddressPolicy.allowsHost("other.home.lan", trusted: trusted))
        let byAddress = PublicAddressPolicy.trustedHosts(for: ServerEnvironment(base: URL(string: "https://192.168.1.5:8443")!))
        XCTAssertTrue(PublicAddressPolicy.allowsHost("192.168.1.5", trusted: byAddress))
        XCTAssertFalse(PublicAddressPolicy.allowsHost("192.168.1.6", trusted: byAddress))
    }

    func testFaviconDomainsMustBePublicNamesNeverAddresses() {
        XCTAssertTrue(PublicAddressPolicy.isPublicDomainName("github.com"))
        for host in ["8.8.8.8", "2606:4700:4700::1111", "localhost", "printer.local", "intranet", "a b.com",
                     "evil.com/../x", "x.com:8080"] {
            XCTAssertFalse(PublicAddressPolicy.isPublicDomainName(host), host)
        }
    }

    // MARK: - Connected address (DNS rebinding)

    func testConnectionsToPrivateAddressesAreRejectedAfterTheFact() {
        typealias C = PublicAddressPolicy.ObservedConnection
        XCTAssertTrue(PublicAddressPolicy.connectionsAreAllowed(
            [C(host: "example.com", remoteAddress: "93.184.216.34", isProxy: false)], trusted: none))
        XCTAssertFalse(PublicAddressPolicy.connectionsAreAllowed(
            [C(host: "example.com", remoteAddress: "93.184.216.34", isProxy: false),
             C(host: "rebind.example", remoteAddress: "127.0.0.1", isProxy: false)], trusted: none),
            "A redirect or rebinding to loopback is caught on the connected address")
        XCTAssertFalse(PublicAddressPolicy.connectionsAreAllowed(
            [C(host: "example.com", remoteAddress: nil, isProxy: false)], trusted: none),
            "An unknown connected address fails closed")
        XCTAssertTrue(PublicAddressPolicy.connectionsAreAllowed(
            [C(host: "example.com", remoteAddress: "10.0.0.8", isProxy: true)], trusted: none),
            "Through a proxy only the proxy's address is visible; documented limit")
        let trusted: Set<String> = ["vault.lan"]
        XCTAssertTrue(PublicAddressPolicy.connectionsAreAllowed(
            [C(host: "vault.lan", remoteAddress: "192.168.1.5", isProxy: false)], trusted: trusted))
    }

    // MARK: - Loader entry checks (no network is reached)

    func testASavedIconOfAServerNoLongerTrustedIsRefused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("icons-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FaviconDiskCache(keychain: EphemeralKeychain(), directory: directory)
        let url = URL(string: "https://192.168.1.10/icon.png")!, icon = Data("icon".utf8)
        disk.write(icon, host: url.absoluteString, server: MetadataIconLoader.diskNamespace)
        let loader = MetadataIconLoader(disk: disk)
        loader.setTrustedServer(ServerEnvironment(base: URL(string: "https://192.168.1.10")!))
        let trusted = try await loader.fetch(url)
        XCTAssertEqual(trusted, icon)
        loader.setTrustedServer(nil)
        do { _ = try await loader.fetch(url); XCTFail("must be refused") } catch { XCTAssertEqual(error as? MetadataIconError, .insecureAddress) }
    }

    func testLoaderRefusesPrivateTargetsBeforeAnyRequest() async {
        let loader = MetadataIconLoader()
        for address in ["https://127.0.0.1/icon.png", "https://localhost/icon.png", "https://[::1]/i.png",
                        "https://printer.local/i.png", "https://169.254.169.254/latest/meta-data"] {
            do {
                _ = try await loader.fetch(URL(string: address)!)
                XCTFail("\(address) must be refused")
            } catch {
                XCTAssertEqual(error as? MetadataIconError, .insecureAddress, address)
            }
        }
    }

    func testRedirectsArePolicedLikeTheFirstRequest() {
        let none: Set<String> = []
        XCTAssertNil(IconDownload.sanitizedRedirect(URLRequest(url: URL(string: "https://127.0.0.1/x")!), trusted: none))
        XCTAssertNil(IconDownload.sanitizedRedirect(URLRequest(url: URL(string: "http://example.com/x")!), trusted: none))
        XCTAssertNil(IconDownload.sanitizedRedirect(URLRequest(url: URL(string: "https://u:p@example.com/x")!), trusted: none))
        var withHeaders = URLRequest(url: URL(string: "https://cdn.example.com/x")!)
        withHeaders.setValue("a=b", forHTTPHeaderField: "Cookie")
        withHeaders.setValue("Basic x", forHTTPHeaderField: "Authorization")
        withHeaders.setValue("https://vault.example.com", forHTTPHeaderField: "Referer")
        let next = IconDownload.sanitizedRedirect(withHeaders, trusted: none)
        XCTAssertNotNil(next)
        XCTAssertNil(next?.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(next?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(next?.value(forHTTPHeaderField: "Referer"))
        XCTAssertEqual(next?.httpShouldHandleCookies, false)
    }
}
