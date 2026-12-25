import XCTest
@testable import VaultPass

final class SSHHostConfigTests: XCTestCase {
    func testRendersHostBlock() {
        let config = SSHHostConfig([.host: "prod", .hostName: "10.0.0.5", .user: "deploy", .port: "2222"])
        XCTAssertEqual(config.rendered(defaultIdentityFile: "~/.ssh/prod"), """
        Host prod
            HostName 10.0.0.5
            User deploy
            Port 2222
            IdentityFile ~/.ssh/prod
            IdentitiesOnly yes

        """)
    }

    func testHostFallsBackToHostNameAndSpacesAreQuoted() throws {
        let text = try XCTUnwrap(SSHHostConfig([.hostName: "example.com", .identityFile: "~/My Keys/id"])
            .rendered(defaultIdentityFile: "unused"))
        XCTAssertTrue(text.hasPrefix("Host example.com\n"))
        XCTAssertTrue(text.contains("IdentityFile \"~/My Keys/id\"\n"))
        XCTAssertNil(SSHHostConfig([.user: "me"]).rendered(defaultIdentityFile: "x"))
    }

    func testRefusesValuesThatCouldAddDirectives() {
        for value in ["a\nProxyCommand evil", "a\rb", "a\u{2028}b", "a\"b", "a\\b", "-oProxyCommand=x", "a\u{0}b"] {
            for field in SSHHostConfig.Field.allCases {
                var config = SSHHostConfig([.host: "ok"])
                config[field] = value
                XCTAssertNil(config.rendered(defaultIdentityFile: "x"), "\(field): \(value.debugDescription)")
            }
        }
        for port in ["0", "65536", "22a", "٢٢"] { XCTAssertNotNil(SSHHostConfig.problem(.port, port)) }
        XCTAssertNil(SSHHostConfig.problem(.port, "22"))
    }

    func testParsesConfigFile() {
        let parsed = SSHHostConfig.parse("""
        # comment
        User ignored-global
        Host prod prod-alias
          HostName = 10.0.0.5
          user deploy # who
          User second
          IdentityFile "~/My Keys/id"
          ProxyCommand nc %h %p
        Match host x
          User nobody
        host=git
        \tPort 443
        Host bad
          Port 99999
        """)
        XCTAssertEqual(parsed, [
            SSHHostConfig([.host: "prod prod-alias", .hostName: "10.0.0.5", .user: "deploy", .identityFile: "~/My Keys/id"]),
            SSHHostConfig([.host: "git", .port: "443"])])
        XCTAssertEqual(SSHHostConfig.parse("Host prod\r\n  User a\r\n"), [SSHHostConfig([.host: "prod", .user: "a"])])
    }

    func testRenderedBlockParsesBack() throws {
        let config = SSHHostConfig([.host: "a b", .hostName: "h", .user: "u", .port: "1", .identityFile: "~/x y"])
        XCTAssertEqual(SSHHostConfig.parse(try XCTUnwrap(config.rendered(defaultIdentityFile: ""))), [config])
    }

    func testCustomFieldRoundTripKeepsOtherFields() {
        let other = CustomField(name: "Other", value: "1", type: .text, linkedId: nil)
        let hidden = CustomField(name: "SSH User", value: "secret", type: .hidden, linkedId: nil)
        var fields = [other, hidden].map { DraftCustomField($0) }
        fields.sshHostConfig = SSHHostConfig([.host: "prod", .user: "deploy"])
        XCTAssertEqual(fields.map(\.name), ["Other", "SSH User", "SSH Host", "SSH User"])
        XCTAssertEqual(fields.sshHostConfig, SSHHostConfig([.host: "prod", .user: "deploy"]))
        XCTAssertEqual(SSHHostConfig.indices(in: fields.map(\.customField)), [2, 3])
        fields.sshHostConfig = SSHHostConfig()
        XCTAssertEqual(fields.map(\.customField), [other, hidden])
    }

    func testAFieldMarkedAsSecretIsNotReadIntoTheConfig() {
        var secret = DraftCustomField(name: "SSH User", type: .text)
        secret.value = "hunter2"
        secret.kind = .password
        let host = DraftCustomField(CustomField(name: "SSH Host", value: "prod", type: .text, linkedId: nil))
        let fields = CustomFieldSectionDraft([host, secret]).fields().map(\.customField)
        XCTAssertEqual(SSHHostConfig(customFields: fields), SSHHostConfig([.host: "prod"]))
        XCTAssertEqual(SSHHostConfig.indices(in: fields).count, 1)
    }

    func testFileName() {
        XCTAssertEqual(SSHHostConfig.fileName(for: "Prod / Server 1"), "prod-server-1")
        XCTAssertEqual(SSHHostConfig.fileName(for: "../../.."), "id_vaultpass")
        XCTAssertEqual(SSHHostConfig.fileName(for: "サーバー"), "id_vaultpass")
    }
}
