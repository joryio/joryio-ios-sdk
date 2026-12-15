#if canImport(UIKit)
import WebKit

/**
 How every web view the SDK renders HTML in plays video (BACKLOG D507): the
 in-app HTML message (InAppWebMessageView) and a placement's HTML item
 (PlacementView).

 - `allowsInlineMediaPlayback = true`: a `<video playsinline>` (the editors'
   Video block always exports it) plays inside the message. On an iPhone the
   WebKit default is false, so a tap on play took the video full screen.
 - `mediaTypesRequiringUserActionForPlayback = .audio`: media that plays sound
   never starts without a tap, while a muted `<video autoplay muted>` (the
   Video block's autoplay is always muted) may start by itself. `.all` (the
   iOS default) would also block the muted autoplay the author asked for;
   `[]` would let a video with sound start on its own. WebKit pauses a video
   that a script unmutes without a tap, so `.audio` never means sound without
   a gesture.

 Embeds from the allow-list (JoryioWebPolicy: YouTube, Vimeo, ...) rely on the
 same setting: an embedded player asked to play inline (YouTube's
 `playsinline=1`, which the editor's YouTube / Vimeo block sets) stays in
 the message instead of taking over the screen.

 Android's WebView is inline by default and keeps
 `mediaPlaybackRequiresUserGesture = true` (InAppMessageRenderer, PlacementView),
 which is the same rule: muted autoplay yes, sound only after a tap.
 */
enum JoryioWebMedia {
    static func configure(_ config: WKWebViewConfiguration) {
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .audio
        // Full screen (BACKLOG D590): an embedded player's full-screen button
        // (YouTube, Vimeo) uses the element Fullscreen API, which WKWebView
        // honours only with this on (iOS 15.4+). Before 15.4 the player
        // stays inline - it never breaks.
        if #available(iOS 15.4, *) {
            config.preferences.isElementFullscreenEnabled = true
        }
    }
}
#endif
