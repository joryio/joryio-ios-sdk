#if canImport(UIKit)
import UIKit
import SwiftUI
#if SWIFT_PACKAGE
// SwiftPM: JoryioUI is its own module. CocoaPods: Joryio/UI is a subspec
// compiled INTO the Joryio module, where this import is a warning that
// fails `pod lib lint` (and so `pod trunk push`).
import Joryio
#endif

/**
 Viewability for a placement item your app draws itself (from `getPlacements`):
 it calls `item.markDisplayed()` once at least half of `view`
 (`Placements.PLACEMENT_VIEWABLE_FRACTION`) was inside its window for one
 second (`InAppDisplay.IN_APP_DISPLAY_DWELL_MS`) without a break, with the app
 active - the rule `PlacementView` applies to the items it draws, through the
 same code. The same name and rule on every Joryio SDK
 (`JoryioPlacementVisibility` on Android, React Native and Unity,
 `trackPlacementVisibility` on the web).

 ```swift
 JoryioPlacementVisibility.track(item, view: heroCard)            // UIKit
 HeroCard(item).joryioPlacementVisibility(item)                   // SwiftUI
 JoryioPlacementVisibility.track(placement, view: emptySpot)      // a held-out person's empty spot
 ```

 It reports once per tracking: scrolling the view away before the second is up
 starts the second again, and once it has reported it stops. It keeps running
 while the view exists, so the return value may be ignored; `cancel()` stops it
 early (for example when the view is reused for another item). Main thread only.
 */
public final class JoryioPlacementVisibility {
    private let tracker: ViewabilityTracker
    private var timer: Timer?

    init(view: UIView, isActive: (() -> Bool)? = nil, startTimer: Bool = true, onViewable: @escaping () -> Void) {
        tracker = isActive.map { ViewabilityTracker(isActive: $0) } ?? ViewabilityTracker()
        tracker.add(view, onViewable)
        guard startTimer else { return }
        // The timer holds this object until it reports, is cancelled or the view is gone.
        let t = Timer(timeInterval: 0.2, repeats: true) { [self] _ in tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Track the view that shows `item`: `item.markDisplayed()` once it was viewable.
    @discardableResult
    public static func track(_ item: PlacementItem, view: UIView) -> JoryioPlacementVisibility {
        JoryioPlacementVisibility(view: view) { item.markDisplayed() }
    }

    /// Track a held-out person's empty spot (`placement.isControl`): `placement.markDisplayed()` once it was viewable.
    @discardableResult
    public static func track(_ placement: Placement, view: UIView) -> JoryioPlacementVisibility {
        JoryioPlacementVisibility(view: view) { placement.markDisplayed() }
    }

    /// The same rule for anything else: `onViewable` runs once, on the main thread.
    /// (The React Native bridge's `<JoryioPlacementVisibility>` uses it.)
    @discardableResult
    public static func track(view: UIView, onViewable: @escaping () -> Void) -> JoryioPlacementVisibility {
        JoryioPlacementVisibility(view: view, onViewable: onViewable)
    }

    /// Stop measuring; nothing is reported after it.
    public func cancel() {
        timer?.invalidate()
        timer = nil
        tracker.removeAll()
    }

    /// One measurement (the timer's tick; tests pass the clock).
    func tick(now: Date = Date()) {
        tracker.tick(now: now)
        if tracker.finished { cancel() }
    }
}

// MARK: SwiftUI

/// An invisible view behind the content, the size of it, that UIKit can measure.
private struct JoryioVisibilityProbe: UIViewRepresentable {
    let identity: ObjectIdentifier
    let onViewable: () -> Void

    final class Coordinator {
        var identity: ObjectIdentifier?
        var tracking: JoryioPlacementVisibility?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.isAccessibilityElement = false
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // A new item in the same view is a new display: track it from zero.
        guard context.coordinator.identity != identity else { return }
        context.coordinator.tracking?.cancel()
        context.coordinator.identity = identity
        context.coordinator.tracking = JoryioPlacementVisibility.track(view: uiView, onViewable: onViewable)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.tracking?.cancel()
    }
}

public extension View {
    /// `item.markDisplayed()` once at least half of this view was on screen for one second (JoryioPlacementVisibility).
    func joryioPlacementVisibility(_ item: PlacementItem) -> some View {
        background(JoryioVisibilityProbe(identity: ObjectIdentifier(item)) { item.markDisplayed() })
    }

    /// For a held-out person's empty spot: `placement.markDisplayed()` once it was on screen for one second.
    func joryioPlacementVisibility(_ placement: Placement) -> some View {
        background(JoryioVisibilityProbe(identity: ObjectIdentifier(placement)) { placement.markDisplayed() })
    }
}
#endif
