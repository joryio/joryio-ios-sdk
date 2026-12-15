import XCTest
@testable import Joryio

/// An in-app `event` trigger's property conditions (the editor's "Property
/// conditions"): the same cases as the web SDK's inapp-trigger-conditions.spec.ts
/// and Android's InAppTriggerConditionsTest.
final class InAppTriggerConditionsTests: XCTestCase {
    private func trigger(_ json: String) throws -> InAppTrigger {
        try JSONDecoder().decode(InAppTrigger.self, from: Data(json.utf8))
    }

    func testAllConditionsMustHold() throws {
        let t = try trigger(#"{"type":"event","event":"Product Added","conditions":[{"property":"cart_value","operator":"gte","value":150},{"property":"currency","operator":"eq","value":"ILS"}]}"#)
        XCTAssertTrue(InAppMessagingManager.triggerFilterMatches(t, ["cart_value": 150, "currency": "ILS"]))
        XCTAssertTrue(InAppMessagingManager.triggerFilterMatches(t, ["cart_value": "199.5", "currency": "ILS"]))
        XCTAssertFalse(InAppMessagingManager.triggerFilterMatches(t, ["cart_value": 149.99, "currency": "ILS"]))
        XCTAssertFalse(InAppMessagingManager.triggerFilterMatches(t, ["cart_value": 200, "currency": "EUR"]))
        XCTAssertFalse(InAppMessagingManager.triggerFilterMatches(t, [:]))
    }

    func testOperatorsAndFailingClosed() throws {
        XCTAssertTrue(InAppMessagingManager.conditionHolds("lte", 3, "3"))
        XCTAssertTrue(InAppMessagingManager.conditionHolds("not_exists", nil, nil))
        XCTAssertFalse(InAppMessagingManager.conditionHolds("gt", nil, 1))
        XCTAssertFalse(InAppMessagingManager.conditionHolds("between", 1, 1))
        // Conditions it cannot read never match.
        let unreadable = try trigger(#"{"type":"event","event":"x","conditions":"nope"}"#)
        XCTAssertFalse(InAppMessagingManager.triggerFilterMatches(unreadable, ["x": 1]))
        let none = try trigger(#"{"type":"event","event":"x"}"#)
        XCTAssertTrue(InAppMessagingManager.triggerFilterMatches(none, ["x": 1]))
        let nested = try trigger(#"{"type":"event","event":"x","conditions":[{"property":"cart.total","operator":"gt","value":1}]}"#)
        XCTAssertTrue(InAppMessagingManager.triggerFilterMatches(nested, ["cart": ["total": 2]]))
    }
}
