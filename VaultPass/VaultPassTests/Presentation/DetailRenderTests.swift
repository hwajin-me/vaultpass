import AppKit
import SwiftUI
import XCTest
@testable import VaultPass

private struct RenderCodeGenerator: GenerateTOTPCodeUseCase {
    func execute(seed: String, at date: Date) async throws -> TOTPCode {
        TOTPCode(digits: "123456", period: 30, secondsRemaining: 20)
    }
}

@MainActor
final class DetailRenderTests: XCTestCase {
    func test_detailFixtures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VAULTPASS_RENDER_DIR"] else { return }
        let destination = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let login = LoginContent(username: "user-alpha", password: "fixture-password", uris: [],
                                 totp: "fixture-seed", notes: "Fixture account", customFields: [])
        let identity = IdentityContent(title: nil, firstName: "Alex", middleName: nil, lastName: "Example",
            address1: "123 Example Street", address2: nil, address3: nil, city: "Seoul", state: nil,
            postalCode: "12345", country: "Korea", company: "Example", email: "alex@example.invalid",
            phone: "010-1234-5678", ssn: nil, username: nil, passportNumber: nil, licenseNumber: nil,
            notes: nil, customFields: [])
        let attachment = Attachment(id: "fixture", fileName: "example.txt", encryptedKey: "", size: 128,
            sizeName: "128 B", url: nil, isUploadIncomplete: false)
        let items = [
            VaultItem(id: "login", name: "Alpha Bank", isFavorite: true, isDeleted: false,
                creationDate: Date(), revisionDate: Date(), content: .login(login), attachments: [attachment]),
            VaultItem(id: "router", name: "Home Router", isFavorite: false, isDeleted: false,
                creationDate: Date(), revisionDate: Date(), content: .secureNote(SecureNoteContent(notes: nil,
                    customFields: [CustomField(name: "vaultpass:template", value: "router", type: .text, linkedId: nil),
                                   CustomField(name: "vaultpass:router.ssid", value: "Home Wi-Fi", type: .text, linkedId: nil)]))),
            VaultItem(id: "identity", name: "Alex Example", isFavorite: false, isDeleted: false,
                creationDate: Date(), revisionDate: Date(), content: .identity(identity))
        ]
        for item in items {
            for width in [520, 760] {
                for dark in [false, true] {
                    let view = ItemDetailView(item: item, faviconLoader: FaviconLoader(), folders: [],
                        onCopy: { _ in }, makeEditViewModel: { _ in fatalError("Render fixtures cannot edit") },
                        makeCodesViewModel: { TOTPCodesViewModel(generate: RenderCodeGenerator()) })
                        .environment(OptionKeyMonitor())
                        .preferredColorScheme(dark ? .dark : .light)
                    let host = NSHostingView(rootView: view)
                    host.frame = NSRect(x: 0, y: 0, width: width, height: 1100)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(150))
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: destination.appendingPathComponent("\(item.id)-\(width)-\(dark ? "dark" : "light").png"))
                    window.contentView = nil
                }
            }
        }
    }
}

private struct RenderCreateItem: CreateVaultItemUseCase {
    func execute(draft: DraftVaultItem) async throws -> VaultItem { throw CancellationError() }
}

extension DetailRenderTests {
    func test_editorAndSheetFixtures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["VAULTPASS_RENDER_DIR"] else { return }
        let destination = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var fixtures: [(String, () -> AnyView, CGSize)] = []
        for (name, type, template) in [
            ("login", ItemType.login, ItemTemplate?.none), ("card", .card, nil),
            ("identity", .identity, nil), ("secure-note", .secureNote, nil),
            ("router", .secureNote, .router), ("bank-account", .secureNote, .bankAccount)
        ] {
            fixtures.append((name, {
                let vm = ItemEditViewModel(type: type, template: template, useCase: RenderCreateItem())
                vm.draft.name = name.capitalized
                return AnyView(ItemEditView(viewModel: vm, isPresented: .constant(true)))
            }, CGSize(width: 600, height: 760)))
        }
        let generator = PasswordGeneratorViewModel(provider: MockRandomnessProvider(), defaults: InMemoryDefaults())
        fixtures.append(("generator", { AnyView(PasswordGeneratorView(viewModel: generator, targetValue: .constant(nil))) }, CGSize(width: 420, height: 520)))
        let item = VaultItem(id: "share", name: "Example Account", isFavorite: false, isDeleted: false,
                             creationDate: Date(), revisionDate: Date(), content: .secureNote(SecureNoteContent(notes: nil, customFields: [])))
        fixtures.append(("share", { AnyView(ShareItemSheet(item: item, organizations: [], collections: [], onShare: { _, _ in })) }, CGSize(width: 520, height: 620)))
        fixtures.append(("send", { AnyView(CreateSendSheet(onCreate: { _ in })) }, CGSize(width: 520, height: 620)))
        for (name, makeView, size) in fixtures {
            for dark in [false, true] {
                let host = NSHostingView(rootView: makeView()
                    .frame(width: size.width, height: size.height)
                    .background(dark ? Color(nsColor: .init(white: 0.12, alpha: 1)) : Color.white)
                    .preferredColorScheme(dark ? .dark : .light))
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(150))
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: destination.appendingPathComponent("editor-\(name)-\(dark ? "dark" : "light").png"))
                window.contentView = nil
            }
        }
    }
}

#if DEBUG
extension DetailRenderTests {
    func testCanvasIsIsolatedAndCoversEveryItemType() {
        let data = CanvasData(empty: false)
        XCTAssertTrue(data.container.isIsolated)
        XCTAssertTrue(CanvasData(empty: true).items.isEmpty)
        XCTAssertEqual(Set(data.items.map(\.id)).count, data.items.count)
        let types = data.items.map { ItemListRow(item: $0, orgName: nil).type }
        XCTAssertEqual(Set(types), Set(ItemType.allCases))
    }

    /// Resolving a masked field needs the same Option-key monitor as the main window.
    func testCanvasHostsMaskedFields() {
        let host = NSHostingView(rootView: CanvasPreview { _ in
            MaskedFieldView(label: "Password", value: "Sample", itemId: "sample")
        })
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 780)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }
}
#endif
