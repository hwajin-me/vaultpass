import XCTest
@testable import VaultPass

private func attachment(_ name: String, id: String? = nil, size: Int = 1_000, incomplete: Bool = false) -> Attachment {
    Attachment(id: id ?? name, fileName: name, encryptedKey: "", size: size, sizeName: "", url: nil,
               isUploadIncomplete: incomplete)
}

private func item(attachments: [Attachment] = [], fields: [CustomField] = [],
                  revision: Date = Date(timeIntervalSince1970: 1)) -> VaultItem {
    VaultItem(id: "cipher", name: "Item", isFavorite: false, isDeleted: false,
              creationDate: Date(timeIntervalSince1970: 0), revisionDate: revision,
              content: .secureNote(SecureNoteContent(notes: nil, customFields: fields)),
              attachments: attachments)
}

// MARK: - Wi-Fi

final class WiFiNetworkTests: XCTestCase {
    func testPayloadEscapesReservedCharacters() {
        let network = WiFiNetwork(ssid: #"My;Net,"\:x"#, password: #"p\a;ss"#, security: "WPA2", hidden: true)
        XCTAssertEqual(network.payload, #"WIFI:T:WPA;S:My\;Net\,\"\\\:x;P:p\\a\;ss;H:true;;"#)
    }

    func testOpenNetworkCarriesNoPassword() {
        XCTAssertEqual(WiFiNetwork(ssid: "Guest", password: "secret", security: "None").payload,
                       "WIFI:T:nopass;S:Guest;P:;;")
    }

    func testCustomFieldsWithSSIDAndWiFiPasswordAreDetected() throws {
        let fields = [CustomField(name: "SSID", value: "Home", type: .text, linkedId: nil),
                      CustomField(name: "Wi-Fi Password", value: "pw", type: .hidden, linkedId: nil),
                      CustomField(name: "Security", value: "WPA3", type: .text, linkedId: nil)]
        let network = try XCTUnwrap(WiFiNetwork(customFields: fields))
        XCTAssertEqual(network.ssid, "Home")
        XCTAssertEqual(network.password, "pw")
        XCTAssertEqual(network.payload, "WIFI:T:SAE;S:Home;P:pw;;")
    }

    func testBothSSIDAndPasswordAreRequired() {
        XCTAssertNil(WiFiNetwork(customFields: [CustomField(name: "SSID", value: "Home", type: .text, linkedId: nil)]))
        XCTAssertNil(WiFiNetwork(customFields: [CustomField(name: "Password", value: "pw", type: .hidden, linkedId: nil),
                                                CustomField(name: "SSID", value: "Home", type: .text, linkedId: nil)]),
                     "a plain Password field is not a Wi-Fi password")
        XCTAssertNil(WiFiNetwork(customFields: [CustomField(name: "SSID", value: " ", type: .text, linkedId: nil),
                                                CustomField(name: "WLAN Key", value: "pw", type: .hidden, linkedId: nil)]))
    }
}

// MARK: - icon.* attachments

final class ItemIconAttachmentTests: XCTestCase {
    func testNamedIconIsChosenByFormatPreference() {
        let attachments = [attachment("report.pdf"), attachment("ICON.SVG"), attachment("Icon.webp"),
                           attachment("icon.png"), attachment("myicon.png"), attachment("vaultpass-icon.png")]
        XCTAssertEqual(ItemIconAttachment.candidate(in: attachments)?.fileName, "icon.png")
        XCTAssertEqual(ItemIconAttachment.candidate(in: [attachment("ICON.SVG"), attachment("Icon.webp")])?.fileName,
                       "Icon.webp")
        XCTAssertTrue(ItemIconAttachment.isSVG(attachment("ICON.SVG")))
    }

    /// The list's paperclip badge and Attachments filter count files, not the item's icon.
    func testIconFilesAreNotCountedAsFiles() {
        let stored = attachment("vaultpass-icon.png", id: "a1")
        XCTAssertFalse(ItemIconAttachment.hasFiles([stored], icon: .attachment("a1")))
        XCTAssertFalse(ItemIconAttachment.hasFiles([stored], icon: nil), "the stored icon is never a file")
        XCTAssertFalse(ItemIconAttachment.hasFiles([attachment("icon.png")], icon: .attachment("icon.png")))
        XCTAssertTrue(ItemIconAttachment.hasFiles([attachment("icon.png")], icon: .symbol("star")),
                      "an icon.* file that is not the icon is an ordinary file")
        XCTAssertTrue(ItemIconAttachment.hasFiles([stored, attachment("report.pdf")], icon: .attachment("a1")))
        XCTAssertFalse(ItemIconAttachment.hasFiles([], icon: nil))
    }

    func testOtherFilesIncompleteUploadsAndLargeFilesAreIgnored() {
        XCTAssertNil(ItemIconAttachment.candidate(in: [attachment("icon.pdf"), attachment("icons.png"),
                                                       attachment("vaultpass-icon.png"), attachment("icon")]))
        XCTAssertNil(ItemIconAttachment.candidate(in: [attachment("icon.png", incomplete: true)]))
        XCTAssertNil(ItemIconAttachment.candidate(in: [attachment("icon.png", size: 10 * 1024 * 1024)]))
    }

    func testMetadataIconWinsOverTheAttachment() {
        let file = attachment("icon.png", id: "att")
        XCTAssertEqual(ItemIconAttachment.icon(metadata: .symbol("star.fill"), attachments: [file]), .symbol("star.fill"))
        XCTAssertEqual(ItemIconAttachment.icon(metadata: nil, attachments: [file]), .attachment("att"))
        XCTAssertTrue(ItemIconAttachment.isUsedAsIcon(file, metadata: nil, attachments: [file]))
        XCTAssertFalse(ItemIconAttachment.isUsedAsIcon(file, metadata: .symbol("star.fill"), attachments: [file]))
    }

    @MainActor
    func testListRowUsesTheIconAttachment() {
        let row = ItemListRow(item: item(attachments: [attachment("ICON.png", id: "att")]), orgName: nil)
        XCTAssertEqual(row.customIcon, .attachment("att"))
        XCTAssertNil(ItemListRow(item: item(), orgName: nil).customIcon)
    }
}

// MARK: - Cache keys

@MainActor
final class DetailCacheKeyTests: XCTestCase {
    func testIconCacheKeyChangesWithRevisionAndAttachment() {
        let first = item(revision: Date(timeIntervalSince1970: 1))
        let edited = item(revision: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(AttachmentIconService.cacheKey(item: first, id: "a"), AttachmentIconService.cacheKey(item: first, id: "a"))
        XCTAssertNotEqual(AttachmentIconService.cacheKey(item: first, id: "a"), AttachmentIconService.cacheKey(item: edited, id: "a"))
        XCTAssertNotEqual(AttachmentIconService.cacheKey(item: first, id: "a"), AttachmentIconService.cacheKey(item: first, id: "b"))
    }

    func testAddressKeyChangesWithRevisionAndAddressButNeverSpellsIt() {
        let address = "1 Infinite Loop\nCupertino"
        let key = AddressLocationCache.key(itemID: "i", revision: Date(timeIntervalSince1970: 1), field: "f", address: address)
        XCTAssertEqual(key, AddressLocationCache.key(itemID: "i", revision: Date(timeIntervalSince1970: 1), field: "f", address: address))
        XCTAssertNotEqual(key, AddressLocationCache.key(itemID: "i", revision: Date(timeIntervalSince1970: 2), field: "f", address: address))
        XCTAssertNotEqual(key, AddressLocationCache.key(itemID: "i", revision: Date(timeIntervalSince1970: 1), field: "f", address: "2 Main St"))
        XCTAssertFalse(key.contains("Infinite"))
    }

    func testAddressLookupCachesResultsButRetriesFailures() async throws {
        var calls = 0
        var failure: Error? = URLError(.notConnectedToInternet)
        let cache = AddressLocationCache { _ in
            calls += 1
            if let failure { throw failure }
            return AddressCoordinate(latitude: 1, longitude: 2)
        }
        do {
            _ = try await cache.locate(["Somewhere"], key: "k")
            XCTFail("A network failure must be reported")
        } catch {
            XCTAssertTrue(error is URLError)
        }
        XCTAssertNil(cache.cached("k"), "failures are not cached")
        failure = nil
        let entry = try await cache.locate(["Somewhere"], key: "k")
        XCTAssertEqual(entry, .found(AddressCoordinate(latitude: 1, longitude: 2)))
        _ = try await cache.locate(["Somewhere"], key: "k")
        XCTAssertEqual(calls, 2)
        cache.removeAll()
        XCTAssertNil(cache.cached("k"))
    }

    /// The whole address, then its first line, then its postal code: the first one found wins.
    func testAddressLookupFallsBackInOrder() async throws {
        var asked: [String] = []
        let cache = AddressLocationCache { query in
            asked.append(query)
            return query == "line" ? AddressCoordinate(latitude: 3, longitude: 4) : nil
        }
        let entry = try await cache.locate(["full", "line", "code"], key: "a")
        XCTAssertEqual(entry, .found(AddressCoordinate(latitude: 3, longitude: 4)))
        XCTAssertEqual(asked, ["full", "line"])
        let missing = try await cache.locate(["x", "y"], key: "b")
        XCTAssertEqual(missing, .notFound)
    }
}

// MARK: - SVG safety

final class SVGIconSafetyTests: XCTestCase {
    private func svg(_ body: String) -> Data {
        Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">\#(body)</svg>"#.utf8)
    }

    func testStaticSelfContainedSVGIsAccepted() {
        XCTAssertTrue(AttachmentIconService.isSafeSVG(svg(#"<rect width="10" height="10" fill="url(#g)"/>"#)))
    }

    func testActiveOrExternalContentIsRefused() {
        for body in [#"<script>alert(1)</script>"#,
                     #"<rect onload="x()"/>"#,
                     #"<image href="https://example.com/a.png"/>"#,
                     #"<image xlink:href="file:///etc/passwd"/>"#,
                     #"<style>@import url(https://example.com/x.css);</style>"#,
                     #"<rect fill="url(https://example.com/p)"/>"#,
                     #"<foreignObject><div/></foreignObject>"#] {
            XCTAssertFalse(AttachmentIconService.isSafeSVG(svg(body)), body)
        }
        XCTAssertFalse(AttachmentIconService.isSafeSVG(Data(#"<!DOCTYPE svg [<!ENTITY a "b">]><svg/>"#.utf8)))
        XCTAssertFalse(AttachmentIconService.isSafeSVG(Data("not svg".utf8)))
    }
}
