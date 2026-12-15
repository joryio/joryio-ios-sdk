import UIKit
import WebKit
#if SWIFT_PACKAGE
// SwiftPM: JoryioUI is its own module. CocoaPods: Joryio/UI is a subspec
// compiled INTO the Joryio module, where this import is a warning that
// fails `pod lib lint` (and so `pod trunk push`).
import Joryio
@_spi(JoryioInternal) import Joryio
#endif

/**
 Renders an in-app campaign's HTML in a WKWebView.

 REPLACES six view classes - Modal, Banner, SlideUp, FullScreen, Card, Custom -
 that between them were ~1,100 lines laying out `title`, `body`, `imageUrl` and
 `buttons` with UIKit. None of it could ever run: the server does not send a
 structured message and never has. It sends `template { html, css }`, because
 the campaign editor is HTML-based.

 The six classes differed only in PLACEMENT, which is a handful of constraints -
 so placement is all this keeps. Content is one WebView.

 Mirrors `packages/sdk-web/src/core/inapp.ts` deliberately: same bridge method
 names, same per-type sizing, same URL safety rule. A template authored once
 then behaves the same on web, Android and iOS, which is the entire point of
 the editor producing one document.
 */
final class InAppWebMessageView: BaseMessageView {
    /// Bridge name. Must match the web SDK and Android, or authored templates
    /// that call `joryioBridge.closeMessage(...)` silently do nothing.
    static let bridgeName = "joryioBridge"

    /// Game blocks (BACKLOG D586): the same script as the web SDK's
    /// inapp-game-script.ts, byte for byte (the backend parity suite checks).
    /// One copy on iOS: the message shim and PlacementView's both inject it.
    static let gameScript = "/*jry-game*/(function(){var R=document.documentElement,PID='';function pid(){if(!PID){var a='',c='abcdefghijklmnopqrstuvwxyz0123456789',i;try{var b=new Uint8Array(24);crypto.getRandomValues(b);for(i=0;i<b.length;i++)a+=c.charAt(b[i]%36)}catch(x){for(i=0;i<24;i++)a+=c.charAt(Math.floor(Math.random()*36))}PID='g'+a}return PID}function up(el,attr){while(el&&el.getAttribute&&!el.hasAttribute(attr))el=el.parentNode;return el&&el.getAttribute?el:null}function fail(why){var end=',sold_out,expired,not_available,not_eligible,limit_reached,'.indexOf(','+why+',')>=0;R.setAttribute('data-jry-game-state',end?'ended':'error');R.setAttribute('data-jry-game-error',why||'error');if(end){var b=document.querySelectorAll('[data-jry-game-play]');for(var k=0;k<b.length;k++){b[k].setAttribute('disabled','');b[k].setAttribute('aria-disabled','true')}}}document.addEventListener('click',function(e){var el=up(e.target,'data-jry-game-play');if(!el)return;var g=up(el,'data-jry-game');if(!g)return;e.preventDefault();var st=R.getAttribute('data-jry-game-state');if(st&&st!=='error')return;var pick=el.getAttribute('data-jry-game-pick');if(pick)R.setAttribute('data-jry-game-pick',pick);R.setAttribute('data-jry-game-state','playing');R.removeAttribute('data-jry-game-error');var ms=parseInt(g.getAttribute('data-jry-game-ms'),10)||0;var b=window.joryioBridge,p=null;try{p=b&&typeof b.playGame==='function'?b.playGame(g.getAttribute('data-jry-game'),pid()):null}catch(x){}if(!p||typeof p.then!=='function'){fail('unavailable');return}p.then(function(r){if(!r||!r.ok){fail(r&&r.reason);return}R.setAttribute('data-jry-game-segment',String(r.segment));R.setAttribute('data-jry-game-result',r.win?'win':'lose');if(r.prizeId)R.setAttribute('data-jry-game-prize',String(r.prizeId));var l=document.querySelectorAll('[data-jry-game-code]');for(var i=0;i<l.length;i++)l[i].textContent=r.code||'';setTimeout(function(){R.setAttribute('data-jry-game-state','done')},ms)},function(){fail('network')})},true)})();/*/jry-game*/"

    /// Countdown blocks (BACKLOG D613): the same script as the web SDK's
    /// inapp-countdown-script.ts, byte for byte (the backend parity suite
    /// checks). One copy on iOS: the message shim and PlacementView's both
    /// inject it. An evergreen block's first-seen time comes from the
    /// bridge's `countdownSeen` (JoryioCountdownSeen): the message document
    /// has no storage of its own.
    static let countdownScript = "/*jry-countdown*/(function(){var M={},T=null;function seen(k,n){var b=window.joryioBridge,v;try{if(b&&typeof b.countdownSeen==='function'){v=Number(b.countdownSeen(k,n));if(v>0)return v}}catch(x){}try{var s=window.localStorage,i='jry-cd:'+k;v=Number(s.getItem(i));if(v>0)return v;s.setItem(i,String(n));return n}catch(x){}if(!M[k])M[k]=n;return M[k]}function q(e,s){return e.querySelector(s)}function show(e,on){if(e)e.style.display=on?'':'none'}function p2(n){return n<10?'0'+n:String(n)}function endOf(el,now){var e=Date.parse(el.getAttribute('data-jry-cd-end')||'');if(e===e)return e;if(el.hasAttribute('data-jry-cd-end'))return NaN;var d=parseInt(el.getAttribute('data-jry-cd-for'),10);return d>0?seen(el.getAttribute('data-jry-countdown')||'cd',now)+d*1000:NaN}function over(el){el.setAttribute('data-jry-cd-state','ended');var a=el.getAttribute('data-jry-cd-ended'),d=q(el,'[data-jry-cd-done]');show(q(el,'[data-jry-cd-live]'),false);if(a==='text'&&d){show(d,true);return}el.style.display='none';if(a!=='close')return;var b=window.joryioBridge,s=el.closest?el.closest('section'):null;if(b&&typeof b.closeMessage==='function'){try{b.closeMessage()}catch(x){}}else if(s)s.style.display='none'}function draw(el,now){if(el.__jryEnd===undefined)el.__jryEnd=endOf(el,now);var E=el.__jryEnd;if(E!==E)return false;var r=Math.floor((E-now)/1000);if(r<=0){over(el);return false}var u=el.querySelectorAll('[data-jry-cd-unit]'),has={},val={},S={d:86400,h:3600,m:60,s:1},o='dhms',i,k;for(i=0;i<u.length;i++)has[u[i].getAttribute('data-jry-cd-unit')]=1;for(i=0;i<4;i++){k=o.charAt(i);if(has[k]){val[k]=Math.floor(r/S[k]);r-=val[k]*S[k]}}for(i=0;i<u.length;i++){var v=q(u[i],'[data-jry-cd-v]'),t=v&&(q(v,'bdi')||v);if(t)t.textContent=p2(val[u[i].getAttribute('data-jry-cd-unit')]||0)}if(el.getAttribute('data-jry-cd-state')!=='live'){el.setAttribute('data-jry-cd-state','live');show(q(el,'[data-jry-cd-live]'),true)}return true}function tick(){var l=document.querySelectorAll('[data-jry-countdown]'),now=Date.now(),any=false;for(var i=0;i<l.length;i++){if(l[i].getAttribute('data-jry-cd-state')!=='ended'&&draw(l[i],now))any=true}if(!any&&T){clearInterval(T);T=null}return any}function go(){if(tick()&&!T)T=setInterval(tick,1000)}if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',go);else go()})();/*/jry-countdown*/"

    // Internal, not private: tests read its tap recognizer (InAppBackdropDismissTests).
    let backdrop = UIView()
    private let container = UIView()
    private var webView: WKWebView!
    private var heightConstraint: NSLayoutConstraint?

    private let html: String
    private let css: String
    /// Custom-code mode: the server marked the message `customCode` AND the
    /// app allows author scripts (`allowHtmlJsInAppMessages` and
    /// `allowCustomScriptsInAppMessages`). Decides the document's policy,
    /// which sub-frames may load, and the web view's data store.
    let customCode: Bool
    /// The message document's own load has been allowed. Every navigation
    /// after it is cancelled (SDK contract v5, 57).
    private var initialLoadStarted = false

    /// Returns nil when the campaign carries no renderable document.
    ///
    /// An empty container the user has to dismiss is worse than no message, and
    /// counting an impression for it would inflate the campaign's reach - so
    /// this refuses to construct rather than presenting a blank.
    ///
    /// A factory rather than a failable `init?`: Swift forbids a failable
    /// initializer overriding BaseMessageView's non-failable one.
    static func make(campaign: InAppCampaign, delegate: InAppMessageViewDelegate?) -> InAppWebMessageView? {
        make(campaign: campaign, delegate: delegate, allowCustomScripts: Joryio.shared.inAppCustomScriptsAllowed)
    }

    /// `allowCustomScripts`: the app's two switches (see `make(campaign:delegate:)`); a parameter so tests can set it.
    static func make(campaign: InAppCampaign, delegate: InAppMessageViewDelegate?, allowCustomScripts: Bool) -> InAppWebMessageView? {
        guard case let .html(html, css)? = campaign.content, !html.isEmpty else {
            return nil
        }
        return InAppWebMessageView(
            campaign: campaign, delegate: delegate, html: html, css: css,
            customCode: allowCustomScripts && campaign.customCode
        )
    }

    private init(campaign: InAppCampaign, delegate: InAppMessageViewDelegate?, html: String, css: String, customCode: Bool) {
        self.html = html
        self.css = css
        self.customCode = customCode
        super.init(campaign: campaign, delegate: delegate)
        setupViews()
        load()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layout

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false

        // Only the screen-blocking types dim the app. A banner or slide-up that
        // dimmed the screen would read as blocking, when the whole point of
        // those types is that the app stays usable behind them.
        let dims = campaign.type == .modal || campaign.type == .fullscreen
        backdrop.backgroundColor = dims
            ? UIColor.black.withAlphaComponent(0.4)
            : .clear
        backdrop.isUserInteractionEnabled = dims
        blocksBackground = dims
        interactionArea = container
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)

        // "Tapping outside closes it" (the message's backdropDismissible,
        // absent = on). Off: a tap outside does nothing; the message's own
        // close controls still work.
        if dims && campaign.backdropDismissible {
            backdrop.addGestureRecognizer(
                UITapGestureRecognizer(target: self, action: #selector(backdropTapped))
            )
        }

        container.backgroundColor = .clear
        container.clipsToBounds = true
        container.layer.cornerRadius = campaign.type == .fullscreen ? 0 : 14
        container.translatesAutoresizingMaskIntoConstraints = false
        addSubview(container)

        let config = WKWebViewConfiguration()
        // Videos play inside the message; sound only after a tap (D507).
        JoryioWebMedia.configure(config)
        // Custom code runs in its own, throwaway website data store: author
        // script can then reach neither the app's shared web cookies nor its
        // web storage, and leaves nothing behind when the message closes.
        if customCode {
            config.websiteDataStore = .nonPersistent()
        }
        config.userContentController.add(BridgeProxy(self), name: Self.bridgeName)
        // The shim is injected rather than concatenated into the document so a
        // template with a stray `</script>` cannot terminate it early.
        config.userContentController.addUserScript(
            WKUserScript(source: shimSource(), injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )

        webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = campaign.type == .fullscreen
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),

            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        applyPlacement()
    }

    /// Placement per type - the only thing the six old view classes really did.
    private func applyPlacement() {
        let guide = safeAreaLayoutGuide

        switch campaign.type {
        case .fullscreen:
            NSLayoutConstraint.activate([
                container.topAnchor.constraint(equalTo: topAnchor),
                container.bottomAnchor.constraint(equalTo: bottomAnchor),
                container.leadingAnchor.constraint(equalTo: leadingAnchor),
                container.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])

        case .banner:
            NSLayoutConstraint.activate([
                container.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
                container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            ])
            setContentHeight(120)

        case .slideup:
            NSLayoutConstraint.activate([
                container.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12),
                container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            ])
            applyWidth(margin: Self.slideupMargin)
            setContentHeight(160)

        case .modal:
            NSLayoutConstraint.activate([
                container.centerYAnchor.constraint(equalTo: centerYAnchor),
                container.centerXAnchor.constraint(equalTo: centerXAnchor),
            ])
            applyWidth(margin: Self.modalMargin)
            setContentHeight(240)

        case .custom:
            NSLayoutConstraint.activate([
                container.centerYAnchor.constraint(equalTo: centerYAnchor),
                container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
                container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            ])
            setContentHeight(240)
        }
    }

    static let modalMargin: CGFloat = 24
    static let slideupMargin: CGFloat = 12

    /**
     Width of a content-sized message: min(maxWidth, screen width - margin on
     each side), as on web and Android. Expressed as constraints rather than a
     number so a rotation or an iPad split-view resize re-fits it for free:
     the width fills the space at high priority and never exceeds maxWidth
     (required), and the margins are a floor. Before this a modal spanned an
     iPad edge to edge, whatever the design was authored for.
     */
    private func applyWidth(margin: CGFloat) {
        let maxWidth = CGFloat(campaign.maxWidth ?? 10_000)
        let fill = container.widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * margin)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: margin),
            container.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -margin),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth),
            fill,
        ])
    }

    /// Height tracks the content in BOTH directions, driven by the bridge's
    /// `setSize`, and is capped so a runaway document cannot cover the whole
    /// screen in a type that is meant to be partial. Beyond the cap the
    /// message scrolls inside itself rather than being clipped.
    private func setContentHeight(_ height: CGFloat) {
        guard campaign.type != .fullscreen else { return }
        let cap = UIScreen.main.bounds.height * 0.9
        let value = CGFloat(InAppSizing.contentHeight(reported: Double(height), cap: Double(cap)))
        webView?.scrollView.isScrollEnabled = height > cap

        if let existing = heightConstraint {
            existing.constant = value
        } else {
            let c = container.heightAnchor.constraint(equalToConstant: value)
            c.isActive = true
            heightConstraint = c
        }
        layoutIfNeeded()
    }

    /**
     The Content-Security-Policy of the message document (JoryioWebPolicy).

     STRICT (every message unless it is custom code): `script-src 'none'` is
     deliberate and stronger than the web SDK's nonce: this document contains
     NO inline script at all - the bridge shim is injected as a WKUserScript,
     which WebKit exempts from the page's CSP. So nothing legitimate needs to
     execute, and nothing the author wrote can. The server keeps the markup as
     written (it drops only <base> and meta refresh), so author script
     elements and on* handlers ARE in this document - this CSP is what stops
     them. Frames are allowed only from the embed allow-list (YouTube, Vimeo,
     Wistia, Loom, Spotify, Google Maps); no network.

     CUSTOM CODE (the server marked the message `customCode` and the app set
     both switches): author scripts run, https network and any https frame -
     in a non-persistent data store, with the same bridge.

     The media directives are the mixed-content control Android enforced with
     MIXED_CONTENT_NEVER_ALLOW and iOS had no equivalent for: an origin-less
     document has no "mixed" for WebKit to detect, so the restriction has to be
     stated. `upgrade-insecure-requests` upgrades an author's http image rather
     than simply breaking it.
     */
    /// Strict: no script at all, embeds from the allow-list. Written out in
    /// full so the parity suite finds the exact text.
    static let strictPolicy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src https: data:; media-src https: data:; font-src https: data:; frame-src https://www.youtube.com https://www.youtube-nocookie.com https://player.vimeo.com https://fast.wistia.net https://fast.wistia.com https://www.loom.com https://open.spotify.com https://www.google.com/maps/ https://maps.google.com; connect-src 'none'; form-action 'none'; base-uri 'none'; upgrade-insecure-requests"

    /// Custom code (exact text shared with every SDK). No nonce.
    static let customCodePolicy = "default-src 'none'; script-src 'unsafe-inline' https:; style-src 'unsafe-inline' https:; img-src https: data:; media-src https: data:; font-src https: data:; frame-src https:; connect-src https:; form-action 'none'; base-uri 'none'; upgrade-insecure-requests"

    static func contentSecurityPolicyMeta(customCode: Bool) -> String {
        JoryioWebPolicy.meta(JoryioWebPolicy.messagePolicy(customCode: customCode))
    }

    // MARK: - Content

    private func load() {
        let document = """
        <!DOCTYPE html>
        <html>
        <head>
        \(Self.contentSecurityPolicyMeta(customCode: customCode))
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <style>
          html,body{margin:0;padding:0;background:transparent;}
          /* Partial types: the body is a normal block at the view's width and
             flow-root keeps its children's margins inside it, so its height
             IS the content's height - see report() below. */
          \(campaign.type == .fullscreen ? "" : "body{display:flow-root;}")
          /* Responsive by default: an authored image keeps its intrinsic size
             otherwise, so anything wider than the device overflows and the
             message can be scrolled sideways. Declared BEFORE the author
             stylesheet, so an explicit width still wins. height:auto keeps the
             aspect ratio when only the width is constrained. */
          img,video{max-width:100%;height:auto;}
          \(campaign.type == .fullscreen ? "html,body{height:100%;}" : "")
        </style>
        <style>\(Self.styleSafe(css))</style>
        </head>
        <body>\(html)</body>
        </html>
        """
        // nil baseURL: the document gets no origin, so it cannot reach
        // app-local files or same-origin storage.
        webView.loadHTMLString(document, baseURL: nil)
    }

    /**
     Author CSS made safe to put inside `<style>` (SDK contract v5, 57).

     `</` is written `<\/`: inside CSS the backslash only escapes the `/`, so
     the rules are unchanged, but the HTML parser can no longer see a
     `</style>` - CSS that closed the element used to add a
     `<meta http-equiv="refresh">` that loaded any remote page into the
     message, bridge attached.
     */
    static func styleSafe(_ css: String) -> String {
        css.replacingOccurrences(of: "</", with: "<\\/")
    }

    /**
     The shim injected into every message.

     Tags the device class so the editor's "mobile only" / "desktop only" rules
     resolve, and reports content height so a non-fullscreen message is exactly
     as tall as its content. Images and web fonts land after `load` and change
     the height, so a single measurement would leave messages clipped - hence
     the ResizeObserver.
     */
    private func shimSource() -> String {
        let cid = campaign.id.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let seen = JoryioCountdownSeen.shared.snapshotJSON()
        return """
        (function(){
          var CID = "\(cid)";
          // Countdown blocks (BACKLOG D613): the first-seen times this device
          // already keeps, so the answer is immediate; a new one is posted
          // to the app, which stores it (JoryioCountdownSeen).
          var SEEN = \(seen);
          try {
            document.documentElement.className +=
              (window.innerWidth <= 480 ? ' jr-vp-mobile' : ' jr-vp-desktop');
          } catch (e) {}

          function post(method, args) {
            try {
              window.webkit.messageHandlers.\(Self.bridgeName).postMessage({
                method: method, campaignId: CID, args: args || {}
              });
            } catch (e) {}
          }

          // Same surface as the web SDK's joryioBridge, so one authored
          // template works on web, Android and iOS unchanged. Every method
          // takes the same arguments as on web; the campaign id the web
          // bootstrap prepends is implied here (one WebView per message).
          var pending = {};
          var seq = 0;
          window.__joryioFormResult = function(id, result) {
            var p = pending[id]; delete pending[id];
            if (p) { p(result || {ok: false}); }
          };
          window.\(Self.bridgeName) = {
            logCustomEvent: function(name, props){ post('logCustomEvent', {name: name, properties: props || {}}); },
            setCustomUserAttribute: function(k, v){ post('setCustomUserAttribute', {key: k, value: v}); },
            changeUser: function(uid){ post('changeUser', {userId: uid}); },
            requestPushPermission: function(){ post('requestPushPermission', {}); },
            logConversion: function(ev){ post('logConversion', {event: ev || 'in_app_conversion'}); },
            logClick: function(action){ post('trackClick', {action: action}); },
            trackClick: function(cid, action){ post('trackClick', {action: action}); },
            closeMessage: function(){ post('closeMessage', {}); },
            navigate: function(url, target){
              // Web passes (url, target); the older native shape was (cid, url, target).
              if (typeof target === 'string' && /^https?:/i.test(target) && !/^https?:/i.test(String(url))) { url = target; target = arguments[2]; }
              post('navigate', {url: url, target: target});
            },
            setSize: function(cid, h){ post('setSize', {height: h}); },
            openUrl: function(url){ post('openUrl', {url: url}); },
            submitForm: function(values){
              return new Promise(function(resolve){
                var id = 'f' + (++seq);
                pending[id] = resolve;
                post('submitForm', {requestId: id, values: values || {}});
              });
            },
            // A game block (BACKLOG D586): the server's draw comes back
            // through the same promise table as a form's answer.
            playGame: function(gameId, playId){
              return new Promise(function(resolve){
                var id = 'g' + (++seq);
                pending[id] = resolve;
                post('playGame', {requestId: id, gameId: String(gameId || ''), playId: String(playId || '')});
              });
            },
            countdownSeen: function(key, now){
              var k = String(key || '');
              if (SEEN[k] > 0) return SEEN[k];
              SEEN[k] = now;
              post('countdownSeen', {key: k, at: now});
              return now;
            }
          };

          // data-joryio-action buttons and plain links, as on web: the sandbox
          // cannot navigate the app, so links go through the bridge.
          document.addEventListener('click', function(e){
            var el = e.target;
            while (el && el !== document.body && el !== document.documentElement) {
              var action = el.getAttribute && el.getAttribute('data-joryio-action');
              if (action && typeof window.\(Self.bridgeName)[action] === 'function') { e.preventDefault(); window.\(Self.bridgeName)[action](el.getAttribute('data-joryio-event') || undefined); return; }
              var tag = el.tagName;
              if (tag === 'A' || tag === 'BUTTON') {
                // As on web: every link and button click is reported, named by
                // data-action when the author gave one. A link opens outside
                // the message without a second click event.
                if (el.type === 'submit') { return; }
                var da = el.getAttribute('data-action');
                var href = tag === 'A' ? el.getAttribute('href') : null;
                post('trackClick', {action: da || (href ? 'link_click' : 'cta_click')});
                if (href && /^(https?:\\/\\/|\\/(?!\\/))/i.test(href)) { e.preventDefault(); post('openUrl', {url: href}); }
                return;
              }
              el = el.parentNode;
            }
          }, true);

          // Forms (data-jry-form): serialise, hand the values to the app, show
          // the answer in place. A redirect goes through navigate.
          document.addEventListener('submit', function(ev){
            var f = ev.target;
            if (!(f && f.tagName === 'FORM' && f.hasAttribute('data-jry-form'))) return;
            ev.preventDefault();
            if (f.getAttribute('data-jry-busy')) return;
            var d = {}, els = f.querySelectorAll('input,select,textarea');
            for (var i = 0; i < els.length; i++) {
              var el = els[i], n = el.name; if (!n || el.disabled) continue;
              if (el.type === 'checkbox') { if (!el.checked) continue; if (d[n] === undefined) d[n] = []; d[n].push(el.value || 'on'); }
              else if (el.type === 'radio') { if (el.checked) d[n] = el.value; }
              else d[n] = el.value;
            }
            function msg(text, ok){
              var b = f.querySelector('[data-jry-message]');
              if (!b) { b = document.createElement('div'); b.setAttribute('data-jry-message', ''); b.setAttribute('role', 'status'); f.appendChild(b); }
              b.textContent = text; b.className = ok ? 'jry-form-success' : 'jry-form-error';
            }
            f.setAttribute('data-jry-busy', '1');
            var btn = f.querySelector('button[type="submit"],input[type="submit"]'); if (btn) btn.disabled = true;
            post('trackClick', {action: 'form_submit'});
            window.\(Self.bridgeName).submitForm(d).then(function(r){
              if (r && r.ok) {
                if (r.redirect) { window.\(Self.bridgeName).navigate(r.redirect, '_top'); return; }
                var all = f.querySelectorAll('input,select,textarea,button'); for (var j = 0; j < all.length; j++) { all[j].disabled = true; }
                msg(r.message || 'Thank you.', true);
              } else {
                msg((r && (r.message || (r.errors && r.errors[0]))) || 'Something went wrong. Please try again.', false);
                f.removeAttribute('data-jry-busy'); if (btn) btn.disabled = false;
              }
            });
          }, true);

          // Game blocks (BACKLOG D586): the same script as the web SDK's
          // inapp-game-script.ts, byte for byte (the backend parity suite checks).
          \(Self.gameScript)

          // Countdown blocks (BACKLOG D613): the same script as the web SDK's
          // inapp-countdown-script.ts, byte for byte (the backend parity suite checks).
          \(Self.countdownScript)

          // The BODY's height, not the root's: the root's scrollHeight is never
          // below the web view's own height, so measuring it let a message grow
          // and never shrink - a modal started at 240pt stayed at least 240pt,
          // and a form replaced by its thank-you line kept the form's height.
          // Same measure as the web SDK.
          function report() {
            try {
              var b = document.body;
              if (!b) return;
              var h = Math.ceil(Math.max(b.scrollHeight, b.getBoundingClientRect().height));
              if (h > 0) post('setSize', {height: h});
            } catch (e) {}
          }
          window.addEventListener('load', report);
          if (window.ResizeObserver && document.body) {
            new ResizeObserver(report).observe(document.body);
          }
          setTimeout(report, 60);
        })();
        """
    }

    // MARK: - Bridge

    fileprivate func handle(method: String, args: [String: Any]) {
        switch method {
        case "setSize":
            if let h = args["height"] as? NSNumber {
                setContentHeight(CGFloat(truncating: h))
            }
        case "closeMessage":
            dismiss()
        case "trackClick":
            let action = (args["action"] as? String) ?? "click"
            delegate?.messageViewClicked(campaign.id, action: action, url: nil)
        case "navigate":
            guard let url = args["url"] as? String else { return }
            delegate?.messageViewClicked(campaign.id, action: "link", url: url)
        case "openUrl":
            // A link the bootstrap already reported as a click: open it, count nothing.
            guard let raw = args["url"] as? String, let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
            let campaignId = campaign.id
            DispatchQueue.main.async {
                LinkRouter.route(url, source: .inApp, campaignId: campaignId) { LinkRouter.openExternally(url) }
            }
        // The rest of the web bridge (BACKLOG C23, 2026-09-26): a bridge call
        // (from the injected shim, e.g. a `data-joryio-action` button) that
        // records an event or an attribute used to do nothing here.
        case "logCustomEvent":
            guard let name = args["name"] as? String, !name.isEmpty else { return }
            Joryio.shared.track(name, properties: (args["properties"] as? [String: Any]) ?? [:])
        case "setCustomUserAttribute":
            guard let key = args["key"] as? String, !key.isEmpty, let value = args["value"] else { return }
            Joryio.shared.setAttribute(key, value: value)
        case "changeUser":
            guard let userId = args["userId"] as? String, !userId.isEmpty else { return }
            Joryio.shared.identify(userId)
        case "requestPushPermission":
            Task { _ = await Joryio.shared.requestPushPermission() }
        case "logConversion":
            Joryio.shared.trackInAppImpression(campaignId: campaign.id, action: "converted")
        case "submitForm":
            guard let requestId = args["requestId"] as? String else { return }
            let values = (args["values"] as? [String: Any]) ?? [:]
            let campaignId = campaign.id
            Task { [weak self] in
                let result = await Joryio.shared.submitInAppForm(campaignId: campaignId, values: values)
                await MainActor.run { self?.deliverFormResult(requestId: requestId, result: result) }
            }
        case "countdownSeen":
            guard let key = args["key"] as? String, let at = args["at"] as? NSNumber else { return }
            JoryioCountdownSeen.shared.record(key: key, at: at.doubleValue)
        case "playGame":
            guard let requestId = args["requestId"] as? String else { return }
            let gameId = (args["gameId"] as? String) ?? ""
            let playId = (args["playId"] as? String) ?? ""
            let campaignId = campaign.id
            Task { [weak self] in
                let result = await Joryio.shared.playInAppGame(campaignId: campaignId, gameId: gameId, playId: playId)
                await MainActor.run { self?.deliverResult(requestId: requestId, result: result) }
            }
        default:
            break
        }
    }

    /// Hand the server's answer back to the message's promise.
    private func deliverFormResult(requestId: String, result: InAppFormSubmitResponse) {
        deliverResult(requestId: requestId, result: result)
    }

    /// Any answer (a form's, a game's) back to the message's promise table.
    private func deliverResult<T: Encodable>(requestId: String, result: T) {
        guard let data = try? JSONEncoder().encode(result), let json = String(data: data, encoding: .utf8) else { return }
        let id = requestId.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript("window.__joryioFormResult('\(id)', \(json));", completionHandler: nil)
    }

    @objc private func backdropTapped() {
        dismiss()
    }

    /**
     WKScriptMessageHandler is retained by the configuration, and the
     configuration is retained by the web view, which the view owns - a direct
     conformance would be a retain cycle that leaks a WebView per message.
     */
    private final class BridgeProxy: NSObject, WKScriptMessageHandler {
        weak var owner: InAppWebMessageView?
        init(_ owner: InAppWebMessageView) { self.owner = owner }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            // Only the message document itself. The handler is visible to
            // every frame, so an embedded player (or, in custom code, any
            // https frame) could otherwise post to the bridge.
            guard
                message.frameInfo.isMainFrame,
                let body = message.body as? [String: Any],
                let method = body["method"] as? String
            else { return }
            owner?.handle(method: method, args: (body["args"] as? [String: Any]) ?? [:])
        }
    }
}

extension InAppWebMessageView: WKNavigationDelegate {
    /**
     The web view loads ONE document - the message - and nothing else (SDK
     contract v5, 57).

     Only the initial `loadHTMLString` (about:blank, main frame) is allowed.
     Every other navigation is cancelled: a meta refresh, a form, a script
     redirect, a frame off the embed allow-list. Everything except a user's
     link tap used to be allowed, so a meta refresh smuggled in through the
     CSS replaced the message with a remote page that ran its own scripts
     with the Joryio bridge (identify, attributes, push prompt) attached.

     The one exception is an iframe of the message loading an embed: an
     https URL on the allow-list (any https URL for custom code). The main
     frame still never leaves the message document, and the bridge answers
     the main frame only (BridgeProxy).

     A link the user taps opens outside the message (http(s) only - the same
     rule as web and Android: `javascript:`, `data:` and `file:` URLs are how
     authored content escapes its container).
     */
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let target = navigationAction.targetFrame
        decisionHandler(decide(
            url: navigationAction.request.url,
            isMainFrame: target?.isMainFrame ?? false,
            isLinkActivated: navigationAction.navigationType == .linkActivated,
            isSubframe: target != nil && target?.isMainFrame == false
        ))
    }

    /**
     The navigation rule, separated so it is testable without WebKit.

     `isSubframe`: the navigation loads INTO an iframe of the message (not a
     new window, which has no target frame). An embed may load there when
     JoryioWebPolicy allows it - the allow-list, or any https frame for
     custom code - the same rule the document's CSP states.
     */
    func decide(url: URL?, isMainFrame: Bool, isLinkActivated: Bool, isSubframe: Bool = false) -> WKNavigationActionPolicy {
        if !initialLoadStarted, !isLinkActivated, isMainFrame, url?.absoluteString == "about:blank" {
            initialLoadStarted = true
            return .allow
        }
        if isSubframe, JoryioWebPolicy.allowsSubframe(url, customCode: customCode) {
            return .allow
        }
        if isLinkActivated, let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            delegate?.messageViewClicked(campaign.id, action: "link", url: url.absoluteString)
        }
        return .cancel
    }
}
