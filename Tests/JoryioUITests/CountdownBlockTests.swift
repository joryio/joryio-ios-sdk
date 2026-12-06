import Foundation
import XCTest
@testable import JoryioUI

/// Countdown blocks (BACKLOG D613): the shared runtime in the message and
/// placement bootstraps, and an evergreen block's first-seen time kept by the
/// app and handed to the document.
final class CountdownBlockTests: XCTestCase {

    private func store() -> JoryioCountdownSeen {
        let name = "countdown-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return JoryioCountdownSeen(defaults: defaults)
    }

    func testFirstSeenIsKeptOnce() {
        let s = store()
        s.record(key: "cd_abc", at: 1_000)
        s.record(key: "cd_abc", at: 5_000)
        XCTAssertEqual(s.all()["cd_abc"], 1_000)
    }

    func testInvalidKeysAreNeverKept() {
        let s = store()
        s.record(key: "bad key!", at: 1_000)
        s.record(key: "", at: 1_000)
        XCTAssertTrue(s.all().isEmpty)
        XCTAssertEqual(s.snapshotJSON(), "{}")
    }

    func testAtMostMaxEntriesTheOldestGoingFirst() {
        let s = store()
        for i in 0...JoryioCountdownSeen.maxEntries { s.record(key: "cd_\(i)", at: Double(1_000 + i)) }
        let all = s.all()
        XCTAssertEqual(all.count, JoryioCountdownSeen.maxEntries)
        XCTAssertNil(all["cd_0"])
        XCTAssertNotNil(all["cd_\(JoryioCountdownSeen.maxEntries)"])
    }

    func testSnapshotIsAJsonObject() throws {
        let s = store()
        s.record(key: "cd_abc", at: 1_000)
        let obj = try JSONSerialization.jsonObject(with: Data(s.snapshotJSON().utf8)) as? [String: Double]
        XCTAssertEqual(obj?["cd_abc"], 1_000)
    }

    func testTheBootstrapsCarryTheSharedRuntime() {
        XCTAssertTrue(InAppWebMessageView.countdownScript.hasPrefix("/*jry-countdown*/"))
        XCTAssertTrue(InAppWebMessageView.countdownScript.hasSuffix("/*/jry-countdown*/"))
        let placement = PlacementView.placementBootstrap()
        XCTAssertTrue(placement.contains(InAppWebMessageView.countdownScript))
        XCTAssertTrue(placement.contains("countdownSeen: function(key, now)"))
    }
}
