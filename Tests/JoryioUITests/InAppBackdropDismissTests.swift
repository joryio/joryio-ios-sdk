import Foundation
import UIKit
import XCTest
@testable import Joryio
@testable import JoryioUI

/// "Tapping outside closes it" (`backdropDismissible`) applies to HTML
/// (Drag & drop / HTML) messages as well as native ones (2026-12-06). Before,
/// an HTML modal always closed on a backdrop tap, whatever the author wanted.
/// Only modal and fullscreen have a backdrop; absent on the wire means on.
final class InAppBackdropDismissTests: XCTestCase {

    private func campaign(kind: String, type: String = "modal", backdropDismissible: Bool?) throws -> InAppCampaign {
        var content: [String: Any] = kind == "html"
            ? ["kind": "html", "html": "<p>Hi</p>", "css": ""]
            : ["kind": "native", "body": "Hi"]
        if let backdropDismissible { content["backdropDismissible"] = backdropDismissible }
        return try TestSupport.campaign(["id": "c-bd", "name": "n", "type": type, "content": content])
    }

    private func taps(_ view: UIView) -> Int {
        (view.gestureRecognizers ?? []).filter { $0 is UITapGestureRecognizer }.count
    }

    func testTheSettingDecodesForBothKindsAndDefaultsToOn() throws {
        for kind in ["html", "native"] {
            XCTAssertTrue(try campaign(kind: kind, backdropDismissible: nil).backdropDismissible, "\(kind): absent means on")
            XCTAssertTrue(try campaign(kind: kind, backdropDismissible: true).backdropDismissible)
            XCTAssertFalse(try campaign(kind: kind, backdropDismissible: false).backdropDismissible)
        }
    }

    func testTheSettingSurvivesTheCampaignCache() throws {
        let data = try JSONEncoder().encode(try campaign(kind: "html", backdropDismissible: false))
        XCTAssertFalse(try JSONDecoder().decode(InAppCampaign.self, from: data).backdropDismissible)
    }

    func testHtmlModalClosesOnTheBackdropOnlyWhenOn() throws {
        let on = try XCTUnwrap(InAppWebMessageView.make(campaign: try campaign(kind: "html", backdropDismissible: nil), delegate: nil, allowCustomScripts: false))
        XCTAssertEqual(taps(on.backdrop), 1)
        let off = try XCTUnwrap(InAppWebMessageView.make(campaign: try campaign(kind: "html", backdropDismissible: false), delegate: nil, allowCustomScripts: false))
        XCTAssertEqual(taps(off.backdrop), 0, "switched off: a tap outside does nothing")
    }

    func testHtmlBannerHasNoBackdropTap() throws {
        let banner = try XCTUnwrap(InAppWebMessageView.make(campaign: try campaign(kind: "html", type: "banner", backdropDismissible: true), delegate: nil, allowCustomScripts: false))
        XCTAssertEqual(taps(banner.backdrop), 0)
    }

    func testNativeModalHonoursTheSameSetting() throws {
        let on = try XCTUnwrap(InAppNativeMessageView.make(campaign: try campaign(kind: "native", backdropDismissible: nil), delegate: nil))
        XCTAssertEqual(taps(on.backdrop), 1)
        let off = try XCTUnwrap(InAppNativeMessageView.make(campaign: try campaign(kind: "native", backdropDismissible: false), delegate: nil))
        XCTAssertEqual(taps(off.backdrop), 0)
    }
}
