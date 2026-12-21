import XCTest
@testable import VaultPass

/// Organization policies from `/api/sync`: decoding, and mapping to Domain policies.
final class PolicyDecodingTests: XCTestCase {
    private func decode(_ policies: Any?) throws -> SyncResponse {
        var json: [String: Any] = [
            "profile": ["id": "account", "email": "test@example.com", "key": "stub", "organizations": []],
            "ciphers": [],
        ]
        if let policies { json["policies"] = policies }
        return try JSONDecoder().decode(SyncResponse.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// The AutoFill extension decodes only what it reads: no folders, collections or policies.
    func testCredentialsOnlyDecodeSkipsUnreadSections() throws {
        let json: [String: Any] = [
            "profile": ["id": "account", "email": "test@example.com", "key": "stub", "organizations": []],
            "ciphers": [], "folders": [["id": "f", "name": "n"]],
            "policies": [["id": "p", "organizationId": "o", "type": 1, "enabled": true]],
            "domains": ["equivalentDomains": [["a.com", "b.com"]], "globalEquivalentDomains": []],
        ]
        let decoder = JSONDecoder()
        decoder.userInfo[SyncResponse.credentialsOnlyKey] = true
        let slim = try decoder.decode(SyncResponse.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(slim.folders.isEmpty)
        XCTAssertTrue(slim.policies.isEmpty)
        XCTAssertEqual(slim.profile.id, "account")
        let full = try JSONDecoder().decode(SyncResponse.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(full.folders.count, 1)
        XCTAssertEqual(slim.domains == nil, full.domains == nil)
    }

    func testMissingPoliciesDecodeAsNone() throws {
        XCTAssertTrue(try decode(nil).policies.isEmpty)
    }

    func testPoliciesDecodeInBothCasingsWithLenientData() throws {
        let response = try decode([
            ["organizationId": "org", "type": 2, "enabled": true,
             "data": ["minLength": "14", "useUpper": true, "minNumbers": 2, "defaultType": "passphrase", "minNumberWords": 5]],
            ["OrganizationId": "org", "Type": 9, "Enabled": true, "Data": ["Minutes": 15, "Action": "lock"]],
            ["organizationId": "org", "type": 5, "enabled": true, "data": NSNull()],
            ["organizationId": "org", "type": 7, "enabled": true, "data": ["disableHideEmail": "true"]],
        ])
        XCTAssertEqual(response.policies.count, 4)
        XCTAssertEqual(response.policies[0].data.minLength, 14, "A number sent as text is read")
        XCTAssertEqual(response.policies[1].data.minutes, 15, "PascalCase keys are read")
        XCTAssertEqual(response.policies[2].data, RawPolicyData(), "Null data reads as no settings")
        XCTAssertEqual(response.policies[3].data.disableHideEmail, true)
    }

    func testOneMalformedPolicyDoesNotDropTheOthersOrTheSync() throws {
        let response = try decode([
            ["organizationId": "org", "type": "not a number", "enabled": true],
            ["organizationId": "org", "type": 6, "enabled": true],
        ])
        XCTAssertEqual(response.policies.map(\.type), [6])
    }

    func testMapperKeepsEnabledKnownPoliciesWithTheirSettings() {
        var generatorData = RawPolicyData()
        generatorData.minLength = 14
        generatorData.useUpper = true
        generatorData.defaultType = "Passphrase"
        var timeoutData = RawPolicyData()
        timeoutData.minutes = 0
        var sendData = RawPolicyData()
        sendData.disableHideEmail = true

        let mapped = PolicyMapper.map([
            RawPolicy(organizationId: "org", type: 2, enabled: true, data: generatorData),
            RawPolicy(organizationId: "org", type: 6, enabled: false),
            RawPolicy(organizationId: "org", type: 99, enabled: true),
            RawPolicy(organizationId: "org", type: 9, enabled: true, data: timeoutData),
            RawPolicy(organizationId: "org", type: 7, enabled: true, data: sendData),
        ])
        XCTAssertEqual(mapped.map(\.type), [.passwordGenerator, .maximumVaultTimeout, .sendOptions],
                       "Disabled and unknown policies are dropped")
        XCTAssertEqual(mapped[0].passwordGenerator,
                       PasswordGeneratorPolicy(defaultKind: .passphrase, minLength: 14, useUppercase: true))
        XCTAssertNil(mapped[1].maximumVaultTimeoutMinutes, "A zero maximum caps nothing")
        XCTAssertTrue(mapped[2].disableHideEmail)
    }
}
