import XCTest
import UIKit
@testable import Joryio

/// Scan 9 (2026-12-05, BACKLOG D598), finding 3: identify() of another person
/// without reset() re-binds the stored push token to them. iOS already did;
/// this pins it so it stays the same as Android and web, which now do too.
final class Scan9IdentifyPushTests: XCTestCase {

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private let ok = Data(#"{"success":true}"#.utf8)

    private func sdk() -> Joryio {
        let defaults = TestSupport.defaults()
        let storage = TestSupport.storage(defaults: defaults)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let sdk = Joryio(environment: Joryio.Environment(
            storage: { _, _ in storage },
            sessionConfiguration: configuration,
            defaults: defaults,
            systemIntegration: false,
            secItemCalls: TestSupport.unlockedKeychain
        ))
        sdk.initialize(sdkKey: "jry_sdk_ios_test", apiHost: "api-eu1.joryio.test", config: TestSupport.sdkConfig()) // gitleaks:allow - the test key every iOS test uses
        return sdk
    }

    private func registrations(for userId: String) -> [StubURLProtocol.Captured] {
        TestSupport.requests("/v1/push/register").filter { $0.json?["userId"] as? String == userId }
    }

    func testIdentifyOfAnotherUserReRegistersTheTokenUnderThem() {
        StubURLProtocol.responder = { [ok] _ in (200, ok) }
        let sdk = sdk()
        sdk.identify("user-a")
        let token = String(repeating: "ab12", count: 16) // an APNs token is hex
        sdk.registerPushToken(token)
        waitUntil { !self.registrations(for: "user-a").isEmpty }

        sdk.identify("user-b")
        waitUntil { !self.registrations(for: "user-b").isEmpty }
        XCTAssertEqual(registrations(for: "user-b").last?.json?["token"] as? String, token)
    }
}
