import Foundation
import UIKit
import WebKit
import XCTest
@testable import Joryio
@testable import JoryioUI

/// Embeds for every HTML document and opt-in custom code for in-app
/// messages: the policy per mode, which sub-frames may load, the
/// `customCode` wire field and the capabilities this build reports.
final class InAppCustomCodeTests: XCTestCase {

    private static let frameSrc = "frame-src https://www.youtube.com https://www.youtube-nocookie.com https://player.vimeo.com https://fast.wistia.net https://fast.wistia.com https://www.loom.com https://open.spotify.com https://www.google.com/maps/ https://maps.google.com"
    private static let customPolicy = "default-src 'none'; script-src 'unsafe-inline' https:; style-src 'unsafe-inline' https:; img-src https: data:; media-src https: data:; font-src https: data:; frame-src https:; connect-src https:; form-action 'none'; base-uri 'none'; upgrade-insecure-requests"

    private func campaign(customCode: Bool?) throws -> InAppCampaign {
        var content: [String: Any] = ["kind": "html", "html": "<p>Hi</p><script>window.x=1</script>", "css": ""]
        if let customCode { content["customCode"] = customCode }
        return try TestSupport.campaign(["id": "c-code", "name": "n", "type": "modal", "content": content])
    }

    // MARK: wire

    func testCustomCodeDecodesAndDefaultsToFalse() throws {
        XCTAssertTrue(try campaign(customCode: true).customCode)
        XCTAssertFalse(try campaign(customCode: false).customCode)
        XCTAssertFalse(try campaign(customCode: nil).customCode, "absent means false")
    }

    func testCustomCodeSurvivesTheCampaignCache() throws {
        let original = try campaign(customCode: true)
        let data = try JSONEncoder().encode(original)
        let cached = try JSONDecoder().decode(InAppCampaign.self, from: data)
        XCTAssertTrue(cached.customCode)
    }

    // MARK: capabilities

    func testCapabilitiesPerSwitch() {
        XCTAssertEqual(InAppMessagingManager.builtInCapabilities(allowHtml: false, allowCustomScripts: false), ["content.native", "placements", "content.data", "cards"])
        XCTAssertEqual(InAppMessagingManager.builtInCapabilities(allowHtml: false, allowCustomScripts: true), ["content.native", "placements", "content.data", "cards"], "custom code needs HTML too")
        let html = InAppMessagingManager.builtInCapabilities(allowHtml: true, allowCustomScripts: false)
        XCTAssertTrue(html.contains("content.embed"))
        XCTAssertFalse(html.contains("content.script"))
        let both = InAppMessagingManager.builtInCapabilities(allowHtml: true, allowCustomScripts: true)
        XCTAssertTrue(both.contains("content.embed"))
        XCTAssertTrue(both.contains("content.script"))
    }

    func testConfigFlagIsOffByDefault() {
        XCTAssertFalse(InAppConfig().allowCustomScriptsInAppMessages)
        XCTAssertTrue(InAppConfig(allowHtmlJsInAppMessages: true, allowCustomScriptsInAppMessages: true).allowCustomScriptsInAppMessages)
    }

    // MARK: policy per mode

    func testStrictPolicyAllowsOnlyTheEmbedList() {
        let strict = JoryioWebPolicy.messagePolicy(customCode: false)
        XCTAssertEqual(JoryioWebPolicy.embedFrameSrc, Self.frameSrc)
        XCTAssertTrue(strict.contains("script-src 'none'"))
        XCTAssertTrue(strict.contains(Self.frameSrc))
        XCTAssertTrue(strict.contains("connect-src 'none'"))
        XCTAssertFalse(strict.contains("unsafe-eval"))
    }

    func testCustomPolicyIsTheSharedText() {
        XCTAssertEqual(JoryioWebPolicy.messagePolicy(customCode: true), Self.customPolicy)
        XCTAssertFalse(Self.customPolicy.contains("nonce"), "a nonce would turn 'unsafe-inline' off")
    }

    @MainActor
    func testMessageModeNeedsBothTheMarkAndTheAppSwitches() throws {
        let marked = try campaign(customCode: true)
        let unmarked = try campaign(customCode: false)
        XCTAssertTrue(try XCTUnwrap(InAppWebMessageView.make(campaign: marked, delegate: nil, allowCustomScripts: true)).customCode)
        XCTAssertFalse(try XCTUnwrap(InAppWebMessageView.make(campaign: marked, delegate: nil, allowCustomScripts: false)).customCode, "the app did not opt in")
        XCTAssertFalse(try XCTUnwrap(InAppWebMessageView.make(campaign: unmarked, delegate: nil, allowCustomScripts: true)).customCode, "the server did not mark it")
        XCTAssertTrue(InAppWebMessageView.contentSecurityPolicyMeta(customCode: false).contains("script-src 'none'"))
        XCTAssertTrue(InAppWebMessageView.contentSecurityPolicyMeta(customCode: true).contains(Self.customPolicy))
    }

    func testPlacementDocumentFramesOnlyTheList() {
        let item = PlacementContent(kind: "html", title: nil, body: nil, imageUrl: nil, buttons: [], closeButton: false, html: "<p>x</p>", css: nil)
        let doc = PlacementView.placementDocument(item)
        XCTAssertTrue(doc.contains(Self.frameSrc))
        XCTAssertTrue(doc.contains("script-src 'none'"))
    }

    // MARK: sub-frames

    func testSubframeRule() {
        let yes = ["https://www.youtube-nocookie.com/embed/abc", "https://www.youtube.com/embed/abc", "https://player.vimeo.com/video/1",
                   "https://fast.wistia.net/embed/iframe/x", "https://www.loom.com/embed/x", "https://open.spotify.com/embed/track/x",
                   "https://www.google.com/maps/embed?pb=x", "https://maps.google.com/maps?q=x"]
        for u in yes { XCTAssertTrue(JoryioWebPolicy.allowsSubframe(URL(string: u), customCode: false), u) }
        let no = ["http://www.youtube.com/embed/abc", "https://www.google.com/search?q=x", "https://evil.example/embed",
                  "https://www.youtube.com.evil.example/x", "https://www.youtube.com:8443/embed/x", "javascript:alert(1)", "about:blank", "data:text/html,x"]
        for u in no { XCTAssertFalse(JoryioWebPolicy.allowsSubframe(URL(string: u), customCode: false), u) }
        XCTAssertTrue(JoryioWebPolicy.allowsSubframe(URL(string: "https://widgets.example/x"), customCode: true), "custom code frames any https")
        XCTAssertFalse(JoryioWebPolicy.allowsSubframe(URL(string: "http://widgets.example/x"), customCode: true))
    }

    @MainActor
    func testMessageNavigationAllowsEmbedSubframesOnly() throws {
        let view = try XCTUnwrap(InAppWebMessageView.make(campaign: try campaign(customCode: false), delegate: nil, allowCustomScripts: false))
        XCTAssertEqual(view.decide(url: URL(string: "about:blank"), isMainFrame: true, isLinkActivated: false), .allow)
        let embed = URL(string: "https://www.youtube-nocookie.com/embed/abc")
        XCTAssertEqual(view.decide(url: embed, isMainFrame: false, isLinkActivated: false, isSubframe: true), .allow)
        XCTAssertEqual(view.decide(url: embed, isMainFrame: true, isLinkActivated: false), .cancel, "the main frame never leaves the message")
        XCTAssertEqual(view.decide(url: embed, isMainFrame: false, isLinkActivated: false, isSubframe: false), .cancel, "a new window is not a sub-frame")
        XCTAssertEqual(view.decide(url: URL(string: "https://evil.example/x"), isMainFrame: false, isLinkActivated: false, isSubframe: true), .cancel)

        let custom = try XCTUnwrap(InAppWebMessageView.make(campaign: try campaign(customCode: true), delegate: nil, allowCustomScripts: true))
        _ = custom.decide(url: URL(string: "about:blank"), isMainFrame: true, isLinkActivated: false)
        XCTAssertEqual(custom.decide(url: URL(string: "https://widgets.example/x"), isMainFrame: false, isLinkActivated: false, isSubframe: true), .allow)
        XCTAssertEqual(custom.decide(url: URL(string: "https://widgets.example/x"), isMainFrame: true, isLinkActivated: false), .cancel)
    }

    func testPlacementNavigationAllowsEmbedSubframesOnly() {
        var loaded = true
        XCTAssertEqual(PlacementWebView.policy(for: .other, url: URL(string: "https://player.vimeo.com/video/1"), isMainFrame: false, loadedDocument: &loaded, onLink: nil, isSubframe: true), .allow)
        XCTAssertEqual(PlacementWebView.policy(for: .other, url: URL(string: "https://widgets.example/x"), isMainFrame: false, loadedDocument: &loaded, onLink: nil, isSubframe: true), .cancel, "strict item: the list only")
        XCTAssertEqual(PlacementWebView.policy(for: .other, url: URL(string: "https://widgets.example/x"), isMainFrame: false, loadedDocument: &loaded, onLink: nil, isSubframe: true, customCode: true), .allow, "custom-code item: any https frame")
        XCTAssertEqual(PlacementWebView.policy(for: .other, url: URL(string: "https://player.vimeo.com/video/1"), isMainFrame: true, loadedDocument: &loaded, onLink: nil), .cancel)
    }

    // MARK: placements (D590 round 2)

    func testPlacementCustomCodeOnlyWithTheMarkAndBothSwitches() {
        var marked = PlacementContent(kind: "html", title: nil, body: nil, imageUrl: nil, buttons: [], closeButton: false, html: "<script>x()</script>", css: nil)
        XCTAssertFalse(marked.customCode, "defaults to false")
        marked.customCode = true
        XCTAssertTrue(PlacementView.runsCustomCode(marked, allowCustomScripts: true))
        XCTAssertFalse(PlacementView.runsCustomCode(marked, allowCustomScripts: false), "the app did not opt in")
        let unmarked = PlacementContent(kind: "html", title: nil, body: nil, imageUrl: nil, buttons: [], closeButton: false, html: "<script>x()</script>", css: nil)
        XCTAssertFalse(PlacementView.runsCustomCode(unmarked, allowCustomScripts: true), "the server did not mark it")
        let custom = PlacementView.placementDocument(marked, customCode: true)
        XCTAssertTrue(custom.contains(Self.customPolicy))
        XCTAssertFalse(custom.contains("script-src 'none'"))
        XCTAssertTrue(PlacementView.placementDocument(marked).contains("script-src 'none'"), "strict unless the view decided custom")
    }

    func testPlacementItemCustomCodeFromTheWireAndToTheBridges() throws {
        let wire = try XCTUnwrap(PlacementItemWire(["id": "i1", "content": ["kind": "html", "html": "<script></script>", "customCode": true]]))
        XCTAssertTrue(try XCTUnwrap(wire.content).customCode)
        let native = try XCTUnwrap(PlacementItemWire(["id": "i2", "content": ["kind": "native", "body": "b", "customCode": true]]))
        XCTAssertFalse(try XCTUnwrap(native.content).customCode, "only an HTML item")
    }

    func testHostDeclaredContentScriptNeedsBothAppSwitches() {
        let declared = ["content.native", "content.html", "content.script"]
        XCTAssertFalse(InAppMessagingManager.narrowHostCapabilities(declared, allowHtml: true, allowCustomScripts: false).contains("content.script"), "a list alone never sends it")
        XCTAssertFalse(InAppMessagingManager.narrowHostCapabilities(declared, allowHtml: false, allowCustomScripts: true).contains("content.script"))
        XCTAssertEqual(InAppMessagingManager.narrowHostCapabilities(declared, allowHtml: true, allowCustomScripts: true), declared)
        XCTAssertFalse(InAppMessagingManager.narrowHostCapabilities(["content.native"], allowHtml: true, allowCustomScripts: true).contains("content.script"), "a list narrows")
    }

    func testPlacementCapabilitiesReportScriptOnlyWithBothSwitches() {
        XCTAssertEqual(Joryio.placementCapabilities(allowHtml: true, declared: nil, allowCustomScripts: true),
                       ["placements", "content.native", "content.data", "content.html", "placements.game", "placements.script"])
        XCTAssertFalse(Joryio.placementCapabilities(allowHtml: true, declared: nil, allowCustomScripts: false).contains("placements.script"))
        XCTAssertFalse(Joryio.placementCapabilities(allowHtml: false, declared: nil, allowCustomScripts: true).contains("placements.script"), "HTML first")
        XCTAssertFalse(Joryio.placementCapabilities(allowHtml: true, declared: ["content.native"], allowCustomScripts: true).contains("placements.script"), "a host renderer says it itself")
        // Scan 8: the app switch is always required - a declared list alone never sends it (same rule as Android, web, RN, Unity).
        XCTAssertFalse(Joryio.placementCapabilities(allowHtml: true, declared: ["content.native", "placements.script"], allowCustomScripts: false).contains("placements.script"))
        XCTAssertTrue(Joryio.placementCapabilities(allowHtml: true, declared: ["content.native", "placements.script"], allowCustomScripts: true).contains("placements.script"))
    }
}
