import Foundation
import WebKit
import XCTest
@testable import JoryioUI

/// A game in a placement item (BACKLOG D640): its reveal is taller than the
/// game, and the item's web view was measured once, at load, with scrolling
/// off - so the reveal was clipped. The bootstrap now reports the body's
/// height whenever it changes, and the view takes it.
final class PlacementGameSizeTests: XCTestCase {

    func testTheBootstrapReportsTheItemHeightWhenItChanges() {
        let b = PlacementView.placementBootstrap()
        XCTAssertTrue(b.contains(InAppWebMessageView.gameScript))
        XCTAssertTrue(b.contains("new ResizeObserver(report).observe(document.body)"))
        XCTAssertTrue(b.contains("post('setSize', {height: h})"))
    }

    func testTheViewTakesALaterHeight() {
        let web = PlacementWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.setContentHeight(120)
        XCTAssertEqual(web.intrinsicContentSize.height, 120)
        web.setContentHeight(260)
        XCTAssertEqual(web.intrinsicContentSize.height, 260)
        web.setContentHeight(0)
        XCTAssertEqual(web.intrinsicContentSize.height, 260)
    }
}
