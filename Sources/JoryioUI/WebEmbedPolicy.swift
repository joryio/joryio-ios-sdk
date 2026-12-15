#if canImport(UIKit)
import Foundation

/**
 What the SDK's HTML documents may embed and run (in-app messages and
 placement items). One place, so the message view and the placement view
 cannot drift - and the same TEXT as the web SDK, Android and the backend
 (`IN_APP_EMBED_FRAME_SRC`), which the backend parity suite checks.

 EMBEDS FOR EVERYONE. Every HTML document may frame the fixed allow-list:
 YouTube (and youtube-nocookie), Vimeo, Wistia, Loom, Spotify and Google
 Maps. Nothing else changes in the strict policy: no author script, no
 network. A sub-frame navigation is allowed only to an https URL on the list
 (`allowsSubframe`), so the CSP and the navigation rule say the same thing.

 CUSTOM CODE (`customCodePolicy`) applies only to a message the server
 marked `customCode`, in an app with both `allowHtmlJsInAppMessages` and
 `allowCustomScriptsInAppMessages` on: author scripts run, the network is
 open (https), any https frame may load. No nonce: a nonce would make WebKit
 ignore 'unsafe-inline'. The bridge shim is a WKUserScript, which WebKit
 exempts from the page's CSP, so it runs in both modes.
 */
enum JoryioWebPolicy {
    /// The embed allow-list, as one CSP directive (byte-identical on every SDK).
    static let embedFrameSrc = "frame-src https://www.youtube.com https://www.youtube-nocookie.com https://player.vimeo.com https://fast.wistia.net https://fast.wistia.com https://www.loom.com https://open.spotify.com https://www.google.com/maps/ https://maps.google.com"

    /// The message document's policy for a mode (the texts live with the
    /// message view, InAppWebMessageView.strictPolicy / customCodePolicy).
    static func messagePolicy(customCode: Bool) -> String {
        customCode ? InAppWebMessageView.customCodePolicy : InAppWebMessageView.strictPolicy
    }

    /// `<meta>` carrying a policy.
    static func meta(_ policy: String) -> String {
        "<meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
    }

    /// Origins of the allow-list (scheme + host), and the one path-scoped entry.
    static let embedOrigins: Set<String> = [
        "https://www.youtube.com", "https://www.youtube-nocookie.com", "https://player.vimeo.com",
        "https://fast.wistia.net", "https://fast.wistia.com", "https://www.loom.com",
        "https://open.spotify.com", "https://maps.google.com",
    ]
    static let embedPathPrefixes = ["https://www.google.com/maps/"]

    /**
     May a sub-frame (an iframe in the document) load `url`? Strict: an https
     URL on the embed allow-list. Custom code: any https URL. Never http,
     data:, javascript:, file: or about: (about:srcdoc inherits the parent's
     CSP and needs no navigation decision of ours to render).
     */
    static func allowsSubframe(_ url: URL?, customCode: Bool) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if customCode { return true }
        if url.port != nil { return false }
        if embedOrigins.contains("https://\(host)") { return true }
        let lower = url.absoluteString.lowercased()
        return embedPathPrefixes.contains { lower.hasPrefix($0) }
    }
}
#endif
