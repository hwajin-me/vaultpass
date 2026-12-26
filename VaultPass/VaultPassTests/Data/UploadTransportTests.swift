import XCTest
@testable import VaultPass

/// Uploads carry the bearer token or a signed URL and follow the same transport rules as requests.
final class UploadTransportTests: XCTestCase {

    func testUploadRefusesPlainHTTP() async throws {
        let client = VaultPassAPIClientImpl()
        let request = URLRequest(url: try XCTUnwrap(URL(string: "http://files.example.com/blob")))
        do {
            _ = try await client.send(request, .uploadData(Data([1]), progress: nil))
            XCTFail("plain HTTP upload accepted")
        } catch APIError.insecureConnection {}
    }

    func testUploadFollowsRedirectsOnlyOnTheSameHost() throws {
        let origin = try XCTUnwrap(URL(string: "https://vault.example.com/api/a"))
        let delegate = TransferProgressDelegate(handler: nil)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: origin)
        let response = try XCTUnwrap(HTTPURLResponse(url: origin, statusCode: 307, httpVersion: nil, headerFields: nil))
        for (target, allowed) in [("https://vault.example.com/api/b", true), ("https://evil.example/b", false),
                                  ("http://vault.example.com/api/b", false)] {
            let request = URLRequest(url: try XCTUnwrap(URL(string: target)))
            nonisolated(unsafe) var followed: URLRequest?
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) { followed = $0 }
            XCTAssertEqual(followed != nil, allowed, target)
        }
    }
}
