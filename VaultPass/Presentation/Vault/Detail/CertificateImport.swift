import SwiftUI
import Security
import CryptoKit
import UniformTypeIdentifiers

struct CertificateImport: View {
    @Binding var draft: DraftVaultItem
    @State private var choosing = false
    @State private var failed = false

    var body: some View {
        Section {
            Button("Choose Certificate or Key…", systemImage: "doc.badge.plus") { choosing = true }
                .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
                    do {
                        let url = try result.get()
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let file = try FileHandle(forReadingFrom: url)
                        defer { try? file.close() }
                        guard let data = try file.read(upToCount: CertificateFile.limit + 1),
                              var info = CertificateFile.inspect(data, extension: url.pathExtension)
                        else { failed = true; return }
                        info["file"] = url.lastPathComponent
                        let fields = ItemTemplate.certificate.serialize(info) + CertificateFile.chunks(data)
                        let retained = draft.metadataFields.filter {
                            !$0.name.hasPrefix(ItemTemplate.certificate.prefix) &&
                            !ItemTemplate.certificate.hides($0.name)
                        }
                        draft.metadataFields = retained + fields.map(DraftCustomField.init)
                        if draft.name.isEmpty { draft.name = url.lastPathComponent }
                        failed = false
                    } catch { failed = true }
                }
            if failed {
                Text("Cannot read file. Choose a supported file up to 32 KiB.").foregroundStyle(.red)
            }
            let fields = draft.metadataFields.map(\.customField)
            ForEach(ItemTemplate.certificate.fields, id: \.key) { field in
                if let value = ItemTemplate.certificate.value(field.key, in: fields) {
                    LabeledContent(field.label, value: value)
                }
            }
        } header: {
            Text("Certificate")
        } footer: {
            Text("PEM, CER, CRT, DER, CSR, P12, PFX or P8 · 32 KiB maximum. Stored as an encrypted Secure Note. Password-protected files stay sealed. After saving, delete and register again to replace.")
        }
    }
}

nonisolated extension CertificateFile {
    /// Inspect public metadata only. Never import an identity into the system keychain.
    static func inspect(_ data: Data, extension ext: String) -> [String: String]? {
        guard !data.isEmpty, data.count <= limit else { return nil }
        var blocks: [(String?, Data)] = []
        if var pem = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           pem.hasPrefix("-----BEGIN ") {
            while !pem.isEmpty {
                guard blocks.count < 16, pem.hasPrefix("-----BEGIN "),
                      let header = pem.split(whereSeparator: \.isNewline).first,
                      header.count > 16, header.count < 80, header.hasSuffix("-----") else { return nil }
                let type = String(header.dropFirst(11).dropLast(5))
                guard let end = pem.range(of: "-----END \(type)-----"), header.endIndex < end.lowerBound,
                      let decoded = Data(base64Encoded: String(pem[header.endIndex..<end.lowerBound].filter { !$0.isWhitespace }))
                else { return nil }
                blocks.append((type, decoded))
                pem = String(pem[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else {
            blocks = [(nil, data)]
        }
        var info = ["size": String(data.count), "digest": hex(Data(SHA256.hash(data: data)))]
        var formats: [String] = []
        for (label, der) in blocks {
            guard let format = identify(der, label: label, suffix: ext.lowercased(), info: &info) else { return nil }
            if !formats.contains(format) { formats.append(format) }
        }
        let prefix = blocks.count > 1 ? "PEM (\(blocks.count)) · " : (blocks[0].0 == nil ? "" : "PEM · ")
        info["format"] = prefix + formats.joined(separator: ", ")
        return info
    }

    private static func identify(_ der: Data, label: String?, suffix: String,
                                 info: inout [String: String]) -> String? {
        guard let nodes = children(der) else { return nil }
        let tags = nodes.map(\.tag)
        let format: String
        if let certificate = SecCertificateCreateWithData(nil, der as CFData) {
            guard label == nil || label == "CERTIFICATE" else { return nil }
            guard info["serial"] == nil else { return "X.509" }
            format = "X.509"
            info["subject"] = SecCertificateCopySubjectSummary(certificate) as String?
            if let serial = SecCertificateCopySerialNumberData(certificate, nil) {
                info["serial"] = hex(serial as Data)
            }
            if let expiry = SecCertificateCopyNotValidAfterDate(certificate) {
                info["expires"] = (expiry as Date).ISO8601Format()
            }
        } else {
            func algorithm(_ node: Node) -> Bool {
                node.tag == 0x30 && children(node.value, wrapped: false)?.first?.tag == 6
            }
            switch tags {
            case [0x30, 0x30, 0x03] where label == nil || label == "CERTIFICATE REQUEST" || label == "NEW CERTIFICATE REQUEST":
                guard let request = children(nodes[0].value, wrapped: false), request.count >= 3,
                      request[0].tag == 2, request[0].value == Data([0]), request[1].tag == 0x30,
                      request[2].tag == 0x30, algorithm(nodes[1]) else { return nil }
                format = "PKCS #10 (CSR)"
            case [2, 0x30, 4] where label == nil || label == "PRIVATE KEY":
                guard nodes[0].value == Data([0]), algorithm(nodes[1]) else { return nil }
                format = "PKCS #8"
            case [0x30, 4] where label == nil || label == "ENCRYPTED PRIVATE KEY":
                guard algorithm(nodes[0]) else { return nil }
                format = "Encrypted PKCS #8"
            case [2, 0x30], [2, 0x30, 0x30]:
                guard label == nil, ["p12", "pfx"].contains(suffix), nodes[0].value == Data([3]),
                      let content = children(nodes[1].value, wrapped: false), content.count == 2,
                      content[0].tag == 6, content[0].value.starts(with: [42,134,72,134,247,13,1,7]),
                      content[1].tag == 0xA0 else { return nil }
                format = "PKCS #12"
            case [0x30, 3] where label == "PUBLIC KEY" && algorithm(nodes[0]): format = "Public key"
            default:
                guard (label == "RSA PRIVATE KEY" && tags == Array(repeating: 2, count: 9))
                    || (label == "EC PRIVATE KEY" && tags.starts(with: [2, 4])) else { return nil }
                format = label ?? "Key"
            }
        }
        return format
    }

    static func intact(_ fields: [CustomField]) -> Bool {
        guard let data = decode(fields) else { return false }
        return ItemTemplate.certificate.value("digest", in: fields) == hex(Data(SHA256.hash(data: data)))
    }

    static func hex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    // Bounded, nonrecursive container identification only. No trust or signature validation.
    private typealias Node = (tag: UInt8, value: Data)
    private static func children(_ data: Data, wrapped: Bool = true) -> [Node]? {
        var bytes = data[...]
        func readLength() -> Int? {
            guard let first = bytes.popFirst() else { return nil }
            if first < 128 { return Int(first) }
            let count = Int(first) - 128
            guard (1...2).contains(count), bytes.count >= count else { return nil }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count).reduce(0) { $0 * 256 + Int($1) }
        }
        if wrapped {
            guard bytes.popFirst() == 0x30, let size = readLength(), size == bytes.count else { return nil }
        }
        var tags: [Node] = []
        while let tag = bytes.popFirst() {
            guard tags.count < 16, let length = readLength(), (length > 0 || tag == 5 || tag == 0xA0 || tag == 0x30), length <= bytes.count else { return nil }
            tags.append((tag, bytes.prefix(length)))
            bytes = bytes.dropFirst(length)
        }
        return tags
    }
}

#if DEBUG
#Preview("Certificate Import") {
    CertificateImport(draft: .constant(DraftVaultItem(CanvasData.samples[0])))
}
#endif
