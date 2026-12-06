import Foundation

/**
 When this device first saw each evergreen countdown block (BACKLOG D613:
 "ends N minutes after the person first sees it").

 Who: this app on this device (the web SDK keeps the same in the site's
 localStorage, `jry-cd:<block id>`; Android in CountdownSeenStore). How long:
 until the app's data is cleared, or the entry is pushed out - at most
 `maxEntries` blocks are kept, the oldest first-seen going first.

 A message document loads without an origin and has no storage, so the
 bootstrap gets the times already kept as a JSON object when it is injected
 (`snapshotJSON`) and posts a new one back (`record`), which is kept only
 when the block has none yet.
 */
final class JoryioCountdownSeen {
    static let shared = JoryioCountdownSeen(defaults: .standard)

    static let defaultsKey = "io.joryio.sdk.countdownSeen"
    /// The most blocks remembered on one device.
    static let maxEntries = 200

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// A block id as the editor writes it.
    static func isValidKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 64 else { return false }
        return key.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "_" || $0 == "-" }
    }

    /// Every kept first-seen time (block id -> epoch milliseconds).
    func all() -> [String: Double] {
        lock.lock(); defer { lock.unlock() }
        return stored()
    }

    /// Keep `at` as the block's first-seen time, unless it already has one.
    func record(key: String, at: Double) {
        guard Self.isValidKey(key), at > 0, at.isFinite else { return }
        lock.lock(); defer { lock.unlock() }
        var map = stored()
        if let existing = map[key], existing > 0 { return }
        map[key] = at
        if map.count > Self.maxEntries {
            for (k, _) in map.sorted(by: { $0.value < $1.value }).prefix(map.count - Self.maxEntries) {
                map.removeValue(forKey: k)
            }
        }
        defaults.set(map, forKey: Self.defaultsKey)
    }

    /// The kept times as a JavaScript object literal (JSON), for the bootstrap.
    func snapshotJSON() -> String {
        let map = all()
        guard !map.isEmpty, let data = try? JSONSerialization.data(withJSONObject: map), let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    private func stored() -> [String: Double] {
        guard let raw = defaults.dictionary(forKey: Self.defaultsKey) else { return [:] }
        var out: [String: Double] = [:]
        for (k, v) in raw {
            if Self.isValidKey(k), let n = v as? NSNumber { out[k] = n.doubleValue }
        }
        return out
    }
}
