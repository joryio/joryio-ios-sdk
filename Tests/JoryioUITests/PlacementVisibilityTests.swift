import Foundation
import UIKit
import WebKit
import XCTest
@testable import Joryio
@testable import JoryioUI

/// D500: JoryioPlacementVisibility, the public viewability helper for an item
/// the app draws itself - at least half on screen for one second, once - and
/// D507: the SDK's web views play video inline, sound only after a tap.
final class PlacementVisibilityTests: XCTestCase {

    private var window: UIWindow!
    private var card: UIView!
    private var reports = 0

    @MainActor
    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        card = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 200))
        window.addSubview(card)
        reports = 0
    }

    @MainActor
    private func tracking() -> JoryioPlacementVisibility {
        JoryioPlacementVisibility(view: card, isActive: { true }, startTimer: false) { [unowned self] in self.reports += 1 }
    }

    private let t0 = Date(timeIntervalSince1970: 1_000)
    private func at(_ ms: Int) -> Date { t0.addingTimeInterval(Double(ms) / 1000) }

    @MainActor
    func testHalfOnScreenForOneSecondReportsOnce() {
        card.frame.origin.y = 844 - 100 // exactly half inside the window
        let v = tracking()
        v.tick(now: at(0))
        v.tick(now: at(500))
        XCTAssertEqual(reports, 0)
        v.tick(now: at(InAppDisplay.IN_APP_DISPLAY_DWELL_MS))
        XCTAssertEqual(reports, 1)
    }

    @MainActor
    func testScrolledAwayBeforeTheSecondReportsNothing() {
        let v = tracking()
        v.tick(now: at(0))
        v.tick(now: at(600))
        card.frame.origin.y = 844 - 99 // less than half
        v.tick(now: at(800))
        card.frame.origin.y = 0
        v.tick(now: at(1_100)) // the dwell started again at 1100
        v.tick(now: at(1_900))
        XCTAssertEqual(reports, 0)
        v.tick(now: at(2_100))
        XCTAssertEqual(reports, 1)
    }

    @MainActor
    func testViewableTwiceReportsOnce() {
        let v = tracking()
        v.tick(now: at(0))
        v.tick(now: at(1_000))
        card.frame.origin.y = 2_000
        v.tick(now: at(1_200))
        card.frame.origin.y = 0
        v.tick(now: at(1_400))
        v.tick(now: at(3_000))
        XCTAssertEqual(reports, 1)
    }

    @MainActor
    func testInTheBackgroundOrCancelledNothingIsReported() {
        let background = JoryioPlacementVisibility(view: card, isActive: { false }, startTimer: false) { [unowned self] in self.reports += 1 }
        background.tick(now: at(0))
        background.tick(now: at(2_000))
        let cancelled = tracking()
        cancelled.tick(now: at(0))
        cancelled.cancel()
        cancelled.tick(now: at(2_000))
        XCTAssertEqual(reports, 0)
    }

    @MainActor
    func testTheSdkWebViewsPlayVideoInlineAndSoundOnlyAfterATap() {
        let config = WKWebViewConfiguration()
        JoryioWebMedia.configure(config)
        XCTAssertTrue(config.allowsInlineMediaPlayback)
        XCTAssertEqual(config.mediaTypesRequiringUserActionForPlayback, .audio)
    }

    @MainActor
    func testAnInAppHtmlMessageWebViewAllowsInlineVideo() throws {
        let c = try TestSupport.campaign(["id": "c-v", "name": "n", "type": "modal",
                                          "content": ["kind": "html", "html": "<video playsinline controls src=\"https://cdn.example/v.mp4\"></video>", "css": ""]])
        let view = try XCTUnwrap(InAppWebMessageView.make(campaign: c, delegate: nil))
        window.addSubview(view)
        let webView = try XCTUnwrap(Mirror(reflecting: view).children.first { $0.label == "webView" }?.value as? WKWebView)
        XCTAssertTrue(webView.configuration.allowsInlineMediaPlayback)
        XCTAssertEqual(webView.configuration.mediaTypesRequiringUserActionForPlayback, .audio)
    }
}
